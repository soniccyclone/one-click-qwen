(in-package :oq)

;;; A session is one pod, from "oq up" until it is terminated. The foreground process holds
;;; the tunnel and ends the pod when it exits.

(defun local-url (port &optional (path ""))
  (format nil "http://127.0.0.1:~a~a" port path))

(defun bind-address ()
  "Address the tunnel listens on: all interfaces inside the container (the wrapper publishes it
on 127.0.0.1 only), localhost otherwise."
  (getenv "OQ_BIND" "127.0.0.1"))

(defun engine-ready-p (port api-key)
  "True when the model server answers /v1/models with at least one model."
  (handler-case
      (multiple-value-bind (body status)
          (dex:get (local-url port "/v1/models")
                   :headers `(("Authorization" . ,(format nil "Bearer ~a" api-key)))
                   :connect-timeout 3 :read-timeout 8 :force-string t)
        (and (= status 200)
             (plusp (length (or (jget (from-json body) "data") #())))))
    (error () nil)))

(defun pod-log-tail (pod-id &optional (lines 1))
  "Last lines of the pod's bootstrap log, or NIL when it cannot be read."
  (handler-case
      (let ((out (jget (exec-in-pod pod-id (list "tail" "-n" (princ-to-string lines)
                                                 "/workspace/oq/logs/bootstrap.log")
                                    :timeout-seconds 10)
                       "stdout")))
        (and out (plusp (length out)) (string-right-trim '(#\Newline) out)))
    (error () nil)))

(defun clock ()
  "Local wall-clock time as HH:MM:SS, for progress lines."
  (multiple-value-bind (s m h) (get-decoded-time) (format nil "~2,'0d:~2,'0d:~2,'0d" h m s)))

(defun pod-status (pod-id)
  "The pod's status; a pod RunPod no longer knows is TERMINATED."
  (handler-case (jget (get-pod pod-id) "status")
    (api-error (e) (if (= (api-error-status e) 404) "TERMINATED" (error e)))))

(defun pod-failure-line (line)
  "True when LINE is the bootstrap's own report that it has failed."
  (and line (search "bootstrap: FAILED" line)))

(defun pod-host-key (pod-id)
  "The pod's SSH host key as reported through RunPod's API, or NIL when sshd is not up yet."
  (handler-case
      (let* ((result (exec-in-pod pod-id (list "cat" "/etc/ssh/ssh_host_ed25519_key.pub")
                                  :timeout-seconds 10))
             (out (jget result "stdout")))
        (and (eql (jget result "exitCode") 0) out (search "ssh-ed25519" out) out))
    (error () nil)))

(defun require-setup (config)
  (unless (anywhere-p config)
    (unless (getf config :datacenter)
      (fail "No datacenter chosen yet. Run: oq init   (or rent wherever there is stock: oq set anywhere yes)"))
    (unless (getf config :volume-id)
      (fail "No storage volume yet. Run: oq init"))))

(defun describe-pod (pod)
  (format nil "~a (~a, ~a)" (jget pod "id") (jget pod "name") (jget pod "status")))

;;; A session knows one pod: the one in its own state file (in OQ_DATA). Pods that other
;;; sessions of this tool created are theirs. Only status, doctor and down --all look at them.

(defun own-live-pod ()
  "This session's pod id while RunPod still has it alive. A record of a dead pod is cleared."
  (let ((id (getf (read-state) :pod-id)))
    (when id
      (cond ((string= (pod-status id) "TERMINATED") (clear-state) nil)
            (t id)))))

(defun own-pod-id ()
  "The pod this session is working with, or an error saying there is none."
  (or (getf (read-state) :pod-id)
      (fail "This session has no pod. Start one with: oq up --yes")))

(defun live-tool-pods ()
  (remove "TERMINATED" (our-pods) :key (lambda (p) (jget p "status")) :test #'string=))

(defun refuse-if-pod-exists ()
  (let ((id (own-live-pod)))
    (when id
      (fail "This session's pod ~a is still alive.~%End it with: oq down" id))))

(defun wait-until (what timeout-seconds interval test)
  "Call TEST every INTERVAL seconds until it returns non-NIL; fail after TIMEOUT-SECONDS."
  (let ((start (get-internal-real-time)))
    (loop
      (let ((value (funcall test)))
        (when value (return value)))
      (when (> (elapsed-since start) timeout-seconds)
        (fail "Gave up waiting for ~a after ~a." what (duration-string timeout-seconds)))
      (sleep interval))))

(defun terminate-and-confirm (pod-id)
  "Terminate the pod and wait until RunPod no longer lists it as alive."
  (say "Terminating pod ~a ..." pod-id)
  (terminate-pod pod-id)
  (handler-case
      (wait-until "RunPod to confirm the pod is gone" 120 3
                  (lambda ()
                    (handler-case
                        (string= (jget (get-pod pod-id) "status") "TERMINATED")
                      (api-error (e) (= (api-error-status e) 404)))))
    (oq-error (e)
      (say "~a~%Check with: oq status" e)
      (return-from terminate-and-confirm nil)))
  (when (equal pod-id (getf (read-state) :pod-id)) (clear-state))
  (say "Pod ~a is gone. Billing for it has stopped." pod-id)
  t)

(defun call-with-interrupts (thunk cleanup)
  "Run THUNK; on Ctrl-C or SIGTERM run CLEANUP once and return."
  (let ((main sb-thread:*current-thread*))
    (sb-sys:enable-interrupt sb-unix:sigterm
                             (lambda (&rest args)
                               (declare (ignore args))
                               (sb-thread:interrupt-thread
                                main (lambda () (error 'sb-sys:interactive-interrupt)))))
    (unwind-protect
         (handler-case (funcall thunk)
           (sb-sys:interactive-interrupt ()
             (say "~%Stopping.")))
      ;; SBCL warns about blocking I/O with interrupts off; that is exactly what is wanted here.
      (handler-bind ((warning #'muffle-warning))
        (sb-sys:without-interrupts (funcall cleanup))))))

(defun wait-for-stock (config)
  "Block until the catalog shows the GPU in our datacenter. Ctrl-C gives up."
  (let ((tries 0))
    (loop
      (let ((stock (handler-case (current-stock config)
                     (api-error (e)
                       ;; A rate-limit reply ends the wait: never keep knocking after RunPod says slow down.
                       (when (eql (api-error-status e) 429) (error e))
                       (say "  (could not check stock: ~a)" e) "NONE"))))
        (unless (string= stock "NONE")
          (return stock)))
      (when (zerop (mod tries 20))
        (say "~a  no ~a in ~a yet; checking every 30 seconds. Ctrl-C to give up."
             (subseq (rfc3339 (get-universal-time)) 11 19) (getf config :gpu-id) (place-name config)))
      (incf tries)
      (sleep 30))))

(defun create-pod-waiting (make-body config wait)
  "Create the pod. With WAIT, keep trying while RunPod has no stock or refuses for capacity."
  (loop
    (let ((stock (if wait
                     (wait-for-stock config)
                     (current-stock config))))
      (when (string= stock "NONE")
        (say "No ~a with ~d GB of RAM in ~a right now. Nothing was created. Current stock:~%"
             (getf config :gpu-id) (getf config :min-ram-gb) (place-name config))
        (print-stock config)
        (fail "Wait for one with: oq up --wait --yes   See other cards with: oq find --all~:[   Or drop the volume and rent anywhere: oq up --anywhere~;~]"
              (anywhere-p config))))
    (handler-case (return (create-pod (funcall make-body)))
      (api-error (e)
        (cond ((and wait (not (member (api-error-status e) '(401 402 403 429))))
               (say "  RunPod would not create it (~a); still waiting." e)
               (sleep 30))
              (t (when (= (api-error-status e) 400)
                   (say "RunPod refused the pod. If this is a capacity problem, current stock is:~%")
                   (ignore-errors (print-stock config)))
                 (error e)))))))

(defun up (engine-name &key hours yes wait debug gpu anywhere)
  (let* ((config (let ((config (load-config)))
                   ;; one-off choices for this session; nothing is saved
                   (when anywhere (setf (getf config :anywhere) t))
                   (when gpu (setf (getf config :gpu-id) (resolve-gpu gpu config)))
                   (require-setup config)
                   config))
         (profile (load-engine (or engine-name (getf config :engine))))
         (hours (or hours (getf config :window-hours)))
         (port (local-port config))
         (api-key (engine-api-key))
         (public-key (ensure-ssh-key))
         (now (get-universal-time)))
    (flet ((make-body ()
             ;; Built at the moment of creation, so time spent waiting for stock is not
             ;; taken out of the session window.
             (setf now (get-universal-time))
             (pod-request profile config :api-key api-key :public-key public-key
                                         :now now :hours hours :debug debug)))
      (unless yes
        (say "This would create the following pod. Nothing has been created.~%")
        (say "~a~%" (to-json (redact-request (make-body)) :pretty t))
        (say "Engine ~a on ~a, context ~:d tokens, for up to ~a hours in ~a."
             (getf profile :name) (getf config :gpu-id) (getf profile :context) hours (place-name config))
        (when (anywhere-p config)
          (say "No storage volume: this session builds the engine and downloads the model first, several minutes of paid time."))
        (say "Add --yes to create it and start paying for it.")
        (return-from up nil))
      (refuse-if-pod-exists)
      (let* ((pod (create-pod-waiting #'make-body config wait))
             (start (get-internal-real-time))
             (pod-id (jget pod "id"))
             (tunnel nil))
        (write-state (list :pod-id pod-id :engine (getf profile :name) :created now
                           :deadline (+ now (round (* hours 3600)))))
        (say "Pod ~a created~@[ in ~a~]: ~a at $~,2f/hour. It ends itself after ~a hours whatever happens here."
             pod-id (jget pod "dataCenterId") (getf config :gpu-id) (or (jget pod "cost") 0) hours)
        (when debug
          (say "Debug: if the engine fails, the pod is kept (and bills) until the session ends or you press Ctrl-C."))
        (call-with-interrupts
         (lambda ()
           (multiple-value-bind (host ssh-port) (wait-for-ssh pod-id)
             (let ((strict (trust-pod-host-key pod-id host ssh-port)))
               (flet ((open-tunnel ()
                        (setf tunnel (start-tunnel host ssh-port port (engine-port)
                                                   :bind (bind-address) :strict strict))))
                 (open-tunnel)
                 (wait-for-engine pod-id port api-key (lambda () tunnel) #'open-tunnel :debug debug)
                 (say "~%Ready in ~a. Engine ~a, context ~:d tokens."
                      (duration-string (elapsed-since start)) (getf profile :name) (getf profile :context))
                 (say "API: ~a   model in opencode: oq/~a" (local-url port "/v1") (opencode-model-id profile))
                 (say "Press Ctrl-C to end the session and terminate the pod.")
                 (watch-session pod-id (getf (read-state) :deadline) (lambda () tunnel) #'open-tunnel)))))
         (lambda ()
           (stop-tunnel tunnel)
           (handler-case (terminate-and-confirm pod-id)
             (error (e)
               (say "Could not confirm the pod is terminated: ~a~%Run: oq down" e)))))))))

(defun wait-for-ssh (pod-id)
  (say "Waiting for the pod to start ...")
  (let ((last-status nil))
    (wait-until "the pod to start" 1200 5
                (lambda ()
                  (let* ((pod (get-pod pod-id))
                         (status (jget pod "status")))
                    (unless (equal status last-status)
                      (say "  pod is ~a" status)
                      (setf last-status status))
                    (when (member status '("EXITED" "ERROR" "TERMINATED") :test #'string=)
                      (fail "The pod went to ~a before it was reachable. Its log:~%~a"
                            status (or (pod-log-tail pod-id 30) "(no log)")))
                    (and (string= status "RUNNING")
                         (pod-ssh-endpoint pod)))))
    (pod-ssh-endpoint (get-pod pod-id))))

(defun trust-pod-host-key (pod-id host ssh-port)
  "Pin the pod's host key, fetched over RunPod's authenticated API. Returns true when pinned."
  (say "Waiting for the pod's SSH server ...")
  (let ((key (handler-case
                 (wait-until "the pod's SSH server" 600 5 (lambda () (pod-host-key pod-id)))
               (oq-error () nil))))
    (cond (key (write-known-host host ssh-port key) t)
          (t (say "Could not read the pod's host key through RunPod; connecting without pinning it.")
             nil))))

(defun wait-for-engine (pod-id port api-key tunnel open-tunnel &key debug)
  (say "Waiting for the model server (the first run downloads the model) ...")
  (let ((last-line nil) (ticks 0) (reported nil))
    (wait-until "the model server" (* 3 3600) 5
                (lambda ()
                  (unless (uiop:process-alive-p (funcall tunnel))
                    (funcall open-tunnel))
                  (or (engine-ready-p port api-key)
                      (progn
                        (when (zerop (mod (incf ticks) 6))
                          (let ((status (pod-status pod-id)))
                            (unless (string= status "RUNNING")
                              (fail "The pod went to ~a while starting. Its log:~%~a"
                                    status (or (pod-log-tail pod-id 40)
                                               "(the pod is gone, so its log cannot be read)"))))
                          (let* ((recent (pod-log-tail pod-id 12))
                                 (failure (and (pod-failure-line recent)
                                               ;; the line itself, timestamp included, so a
                                               ;; second failure after a retry is a new one
                                               (find-if #'pod-failure-line
                                                        (uiop:split-string recent :separator '(#\Newline))
                                                        :from-end t))))
                            (when (and failure (not (equal failure reported)))
                              (setf reported failure)
                              (say "~%The engine failed to start. The end of the pod's log:~%~a"
                                   (or (pod-log-tail pod-id 40) recent))
                              (unless debug
                                (fail "The engine failed to start; see the log above. To keep the pod next time: oq up --debug --yes"))
                              (say "~%Debug: the pod is still up and still billing. From another terminal:")
                              (say "  oq exec <command>   run something in the pod")
                              (say "  oq retry            send the engine scripts again and restart the engine")
                              (say "Ctrl-C here ends the pod.~%")))
                          (let ((line (pod-log-tail pod-id)))
                            (when (and line (not (equal line last-line)))
                              (say "  ~a" line)
                              (setf last-line line))))
                        nil))))))

(defun last-request-line (pod-id)
  "The engine's most recent finished request, shortened, or NIL. Engines log these differently;
this understands qwengine's and returns NIL for anything else."
  (let* ((result (ignore-errors
                  (exec-in-pod pod-id (list "sh" "-c" "grep -a 'request [0-9]* done' /workspace/oq/logs/bootstrap.log | tail -n 1")
                               :timeout-seconds 10)))
         (line (and result (jget result "stdout"))))
    (when (and line (plusp (length line)))
      (flet ((field (name)
               (let ((at (search (format nil "~a=" name) line)))
                 (when at
                   (let* ((start (+ at (length name) 1))
                          (end (or (position #\Space line :start start) (length line))))
                     (string-right-trim '(#\Newline) (subseq line start end)))))))
        (let ((number (let ((at (search "request " line)))
                        (and at (parse-integer line :start (+ at 8) :junk-allowed t)))))
          (when (and number (field "completion"))
            (format nil "request ~d: ~a tokens in ~a, ~a tok/s, prompt ~a"
                    number (field "completion") (or (field "total") "?")
                    (or (field "decode") "?") (or (field "prompt") "?"))))))))

(defun watch-session (pod-id deadline tunnel open-tunnel)
  "Keep the tunnel up until the pod ends, the window closes, or the user stops us.
The tunnel is checked every few seconds on its own; the slower checks that talk to RunPod
cannot hold it up."
  (let ((ticks 0) (last-request nil) (start (get-universal-time)))
    (loop
      (sleep 5)
      (incf ticks)
      (unless (uiop:process-alive-p (funcall tunnel))
        (say "~a  tunnel dropped; reconnecting." (clock))
        (funcall open-tunnel))
      (when (and deadline (> (get-universal-time) deadline))
        (say "The session window has ended.")
        (return))
      (when (zerop (mod ticks 6))               ; every 30 seconds
        (let ((status (handler-case (pod-status pod-id)
                        (error () "UNKNOWN"))))
          (when (member status '("EXITED" "ERROR" "TERMINATED") :test #'string=)
            (say "The pod is ~a. Ending the session." status)
            (return)))
        (let ((line (last-request-line pod-id)))
          (when (and line (not (equal line last-request)))
            (setf last-request line)
            (say "~a  ~a" (clock) line))))
      (when (zerop (mod ticks 120))             ; every 10 minutes
        (say "~a  up ~a~@[, ~a left~]. Ctrl-C ends the session."
             (clock) (duration-string (- (get-universal-time) start))
             (and deadline (duration-string (max 0 (- deadline (get-universal-time))))))))))

(defun down (&key all)
  "End this session's pod. With ALL, end every pod this tool created on the account."
  (if all
      (let ((pods (live-tool-pods)))
        (if pods
            (dolist (pod pods) (terminate-and-confirm (jget pod "id")))
            (say "No pods from this tool exist."))
        (clear-state))
      (let ((id (own-live-pod)))
        (if id
            (terminate-and-confirm id)
            (let ((others (ignore-errors (live-tool-pods))))
              (say "This session has no pod.")
              (when others
                (say "~d other pod~:p from this tool ~:*~[~;is~:;are~] alive (another session, or a leftover). See: oq status   End them all: oq down --all"
                     (length others))))))))

(defun status ()
  (let ((pods (our-pods))
        (state (read-state))
        (now (get-universal-time)))
    (if (null pods)
        (say "No pods from this tool exist.~:[ Nothing is billing.~; Nothing is billing except the storage volume.~]"
             (getf (load-config) :volume-id))
        (print-table
         '("POD" "NAME" "STATUS" "AGE" "$/HOUR" "COST SO FAR" "NOTE")
         (loop for pod in pods
               for created = (parse-rfc3339 (jget pod "createdAt"))
               for age = (and created (- now created))
               for rate = (or (jget pod "cost") 0)
               collect (list (jget pod "id") (jget pod "name") (jget pod "status")
                             (if age (duration-string age) "?")
                             (format nil "~,2f" rate)
                             (if age (format nil "$~,2f" (* rate (/ age 3600.0))) "?")
                             (cond ((equal (jget pod "id") (getf state :pod-id)) "current session")
                                   ((string= (jget pod "status") "EXITED") "stopped; remove with oq down --all")
                                   (t "another session, or a leftover (oq down --all ends it)"))))))
    (handler-case
        (let ((balance (account-balance)))
          (say "Account balance: $~,2f" (or (jget balance "balanceAmount") 0)))
      (error () nil))
    pods))

(defun logs (&key (lines 60))
  (say "~a" (or (pod-log-tail (own-pod-id) lines) "(the pod has no log yet)")))

;;; Working inside a pod that is already up

(defun current-pod-id () (own-pod-id))

(defun pod-exec (arguments &key (timeout 25))
  "Run a command in the pod and print what it printed. One argument is run through sh -c."
  (unless arguments (fail "Give a command, for example: oq exec nvidia-smi"))
  (let* ((command (if (rest arguments) arguments (list "sh" "-c" (first arguments))))
         (result (exec-in-pod (current-pod-id) command :timeout-seconds timeout))
         (out (jget result "stdout")) (err (jget result "stderr")))
    (when (plusp (length out)) (write-string out) (fresh-line))
    (when (plusp (length err)) (write-string err *error-output*) (fresh-line *error-output*))
    (when (jget result "timedOut")
      (say "(stopped after ~d seconds, RunPod's limit for one command; start long jobs with nohup ... &)" timeout))
    (eql (jget result "exitCode") 0)))

(defun send-file-to-pod (pod-id text path)
  "Write TEXT to PATH in the pod, in pieces small enough for RunPod's exec call."
  (let ((encoded (base64 text)) (part (format nil "~a.b64" path)))
    (exec-in-pod pod-id (list "rm" "-f" part))
    (loop for start from 0 below (length encoded) by 3000
          do (exec-in-pod pod-id (list "sh" "-c" "printf %s \"$1\" >> \"$2\"" "sh"
                                       (subseq encoded start (min (length encoded) (+ start 3000)))
                                       part)))
    (let ((result (exec-in-pod pod-id (list "sh" "-c" "base64 -d \"$1\" > \"$2\" && rm -f \"$1\"" "sh" part path))))
      (unless (eql (jget result "exitCode") 0)
        (fail "Could not write ~a in the pod: ~a" path (jget result "stderr"))))))

(defun retry ()
  "Send this machine's copy of the engine scripts to the pod and restart the engine there."
  (let* ((pod-id (current-pod-id))
         (engine (or (getf (read-state) :engine) (fail "No session on record; cannot tell which engine to restart."))))
    (send-file-to-pod pod-id (engine-script engine "install.sh") "/opt/oq/install.sh")
    (send-file-to-pod pod-id (engine-script engine "serve.sh") "/opt/oq/serve.sh")
    (exec-in-pod pod-id (list "touch" "/opt/oq/retry"))
    (say "Sent install.sh and serve.sh for ~a and asked the pod to restart the engine." engine)
    (say "Watch it in the oq up terminal, or with: oq logs")
    (say "Settings from profile.sexp are fixed when the pod is created; to try a different one, export it in serve.sh.")))

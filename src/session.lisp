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
  (unless (getf config :datacenter)
    (fail "No datacenter chosen yet. Run: oq init"))
  (unless (getf config :volume-id)
    (fail "No storage volume yet. Run: oq init")))

(defun describe-pod (pod)
  (format nil "~a (~a, ~a)" (jget pod "id") (jget pod "name") (jget pod "status")))

(defun refuse-if-pod-exists ()
  (let ((pods (remove "TERMINATED" (our-pods) :key (lambda (p) (jget p "status")) :test #'string=)))
    (when pods
      (fail "A pod from this tool already exists: ~{~a~^, ~}.~%End it with: oq down" (mapcar #'describe-pod pods)))))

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
  (clear-state)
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

(defun up (engine-name &key hours yes)
  (let* ((config (let ((config (load-config))) (require-setup config) config))
         (profile (load-engine (or engine-name (getf config :engine))))
         (hours (or hours (getf config :window-hours)))
         (port (getf config :local-port))
         (api-key (engine-api-key))
         (public-key (ensure-ssh-key))
         (now (get-universal-time))
         (body (pod-request profile config :api-key api-key :public-key public-key
                                           :now now :hours hours)))
    (unless yes
      (say "This would create the following pod. Nothing has been created.~%")
      (say "~a~%" (to-json (redact-request body) :pretty t))
      (say "Engine ~a, context ~:d tokens, for up to ~a hours in ~a."
           (getf profile :name) (getf profile :context) hours (getf config :datacenter))
      (say "Add --yes to create it and start paying for it.")
      (return-from up nil))
    (refuse-if-pod-exists)
    (let ((stock (datacenter-stock config (getf config :datacenter))))
      (when (string= stock "NONE")
        (say "No ~a with ~d GB of RAM in ~a right now. Nothing was created. Current stock:~%"
             (getf config :gpu-id) (getf config :min-ram-gb) (getf config :datacenter))
        (print-stock config)
        (fail "Try again later, or choose another datacenter with: oq init")))
    (let* ((start (get-internal-real-time))
           (pod (handler-case (create-pod body)
                  (api-error (e)
                    (when (= (api-error-status e) 400)
                      (say "RunPod refused the pod. If this is a capacity problem, current stock is:~%")
                      (ignore-errors (print-stock config)))
                    (error e))))
           (pod-id (jget pod "id"))
           (tunnel nil))
      (write-state (list :pod-id pod-id :engine (getf profile :name) :created now
                         :deadline (+ now (round (* hours 3600)))))
      (say "Pod ~a created at $~,2f/hour. It ends itself after ~a hours whatever happens here."
           pod-id (or (jget pod "cost") 0) hours)
      (call-with-interrupts
       (lambda ()
         (multiple-value-bind (host ssh-port) (wait-for-ssh pod-id)
           (let ((strict (trust-pod-host-key pod-id host ssh-port)))
             (flet ((open-tunnel ()
                      (setf tunnel (start-tunnel host ssh-port port (engine-port)
                                                 :bind (bind-address) :strict strict))))
               (open-tunnel)
               (wait-for-engine pod-id port api-key (lambda () tunnel) #'open-tunnel)
               (say "~%Ready in ~a. Engine ~a, context ~:d tokens."
                    (duration-string (elapsed-since start)) (getf profile :name) (getf profile :context))
               (say "API: ~a   model in opencode: oq/~a" (local-url port "/v1") (opencode-model-id profile))
               (say "Press Ctrl-C to end the session and terminate the pod.")
               (watch-session pod-id (getf (read-state) :deadline) (lambda () tunnel) #'open-tunnel)))))
       (lambda ()
         (stop-tunnel tunnel)
         (handler-case (terminate-and-confirm pod-id)
           (error (e)
             (say "Could not confirm the pod is terminated: ~a~%Run: oq down" e))))))))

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

(defun wait-for-engine (pod-id port api-key tunnel open-tunnel)
  (say "Waiting for the model server (the first run downloads the model) ...")
  (let ((last-line nil) (ticks 0))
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
                          (let ((recent (pod-log-tail pod-id 12)))
                            (when (pod-failure-line recent)
                              (let ((hold (uiop:getenvp "OQ_FAIL_HOLD")))
                                (say "~%The engine failed to start. The end of the pod's log:~%~a"
                                     (or (pod-log-tail pod-id 40) recent))
                                (when hold
                                  (say "~%OQ_FAIL_HOLD is set: the pod stays up, and bills, for up to ~a seconds so it can be inspected. Ctrl-C ends it now."
                                       hold)
                                  (loop while (string= (pod-status pod-id) "RUNNING") do (sleep 10))))
                              (fail "The engine failed to start; see the log above.")))
                          (let ((line (pod-log-tail pod-id)))
                            (when (and line (not (equal line last-line)))
                              (say "  ~a" line)
                              (setf last-line line))))
                        nil))))))

(defun watch-session (pod-id deadline tunnel open-tunnel)
  "Keep the tunnel up until the pod ends, the window closes, or the user stops us."
  (loop
    (sleep 20)
    (unless (uiop:process-alive-p (funcall tunnel))
      (say "Tunnel dropped; reconnecting.")
      (funcall open-tunnel))
    (let ((status (handler-case (jget (get-pod pod-id) "status")
                    (api-error (e) (if (= (api-error-status e) 404) "TERMINATED" "UNKNOWN"))
                    (error () "UNKNOWN"))))
      (when (member status '("EXITED" "ERROR" "TERMINATED") :test #'string=)
        (say "The pod is ~a. Ending the session." status)
        (return)))
    (when (and deadline (> (get-universal-time) deadline))
      (say "The session window has ended.")
      (return))))

(defun down ()
  (let ((pods (remove "TERMINATED" (our-pods) :key (lambda (p) (jget p "status")) :test #'string=)))
    (cond ((null pods)
           (clear-state)
           (say "No pods from this tool exist."))
          (t (dolist (pod pods)
               (terminate-and-confirm (jget pod "id")))))))

(defun status ()
  (let ((pods (our-pods))
        (state (read-state))
        (now (get-universal-time)))
    (if (null pods)
        (say "No pods from this tool exist. Nothing is billing except the storage volume.")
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
                                   ((string= (jget pod "status") "EXITED") "stopped; remove with oq down")
                                   (t "leftover; remove with oq down"))))))
    (handler-case
        (let ((balance (account-balance)))
          (say "Account balance: $~,2f" (or (jget balance "balanceAmount") 0)))
      (error () nil))
    pods))

(defun logs (&key (lines 60))
  (let ((pod-id (or (getf (read-state) :pod-id)
                    (jget (first (our-pods)) "id")
                    (fail "No pod is running."))))
    (say "~a" (or (pod-log-tail pod-id lines) "(the pod has no log yet)"))))

(in-package :oq)

;;; The command line.

(defun prompt (question &optional default)
  (format t "~a~@[ [~a]~]: " question default)
  (finish-output)
  (let ((line (string-trim '(#\Space #\Tab #\Return) (or (read-line *standard-input* nil) ""))))
    (if (zerop (length line)) default line)))

(defun yes-p (question)
  (member (prompt (format nil "~a (yes/no)" question) "no") '("y" "yes") :test #'string-equal))

;;; init

(defun init ()
  (say "one-click-qwen setup. Nothing that costs money happens without a yes.~%")
  (unless (or (getenv "RUNPOD_API_KEY") (read-secret "runpod.key"))
    (let ((key (prompt "RunPod API key (console, Settings, API Keys)")))
      (unless key (fail "No key given."))
      (write-secret "runpod.key" key)))
  (handler-case (say "Key accepted. Account balance: $~,2f~%" (or (jget (account-balance) "balanceAmount") 0))
    (api-error (e) (when (= (api-error-status e) 401)
                     (ignore-errors (delete-file (secret-path "runpod.key"))))
      (error e)))
  (ensure-ssh-key)
  (engine-api-key)
  (let* ((config (load-config))
         (rows (print-stock config)))
    (terpri)
    (let ((datacenter (or (getf config :datacenter)
                          (prompt "Datacenter for a storage volume, or \"any\" for no volume and whichever datacenter has stock (empty to stop here)"))))
      (when (and datacenter (string-equal datacenter "any"))
        (set-config :anywhere t)
        (say "~%No volume: each session rents wherever there is stock, then builds the engine and downloads the model.")
        (say "Setup is complete. Next: oq opencode --write   then: oq up --yes")
        (return-from init t))
      (unless datacenter
        (say "Stopped before choosing a datacenter. Watch stock with: oq find --log   Then run oq init again.")
        (return-from init nil))
      (let ((row (find datacenter rows :key #'first :test #'string-equal)))
        (unless row (fail "~a is not in the list above." datacenter))
        (unless (fifth row) (fail "~a does not offer network volumes." (first row)))
        (setf datacenter (first row)))
      (setf config (set-config :datacenter datacenter))
      (cond ((getf config :volume-id)
             (say "Using existing volume ~a." (getf config :volume-id)))
            (t
             (let ((existing (find-if (lambda (v) (and (equal (jget v "name") (getf config :volume-name))
                                                       (equal (jget v "dataCenter") datacenter)))
                                      (list-volumes))))
               (cond (existing
                      (set-config :volume-id (jget existing "id"))
                      (say "Found your existing volume ~a in ~a." (jget existing "id") datacenter))
                     ((yes-p (format nil "Create a ~d GB storage volume in ~a? It bills monthly from now until you delete it"
                                     (getf config :volume-gb) datacenter))
                      (let ((volume (create-volume (getf config :volume-name) (getf config :volume-gb) datacenter)))
                        (set-config :volume-id (jget volume "id"))
                        (say "Created volume ~a." (jget volume "id"))))
                     (t (say "No volume created. Run oq init again when ready.")
                        (return-from init nil))))))
      (say "~%Setup is complete. Next: oq opencode --write   then: oq up --yes")
      t)))

;;; doctor

(defun doctor ()
  (let ((config (load-config)) (ok t))
    (flet ((check (label thunk)
             (multiple-value-bind (good note)
                 (handler-case (funcall thunk)
                   (error (e) (values nil (princ-to-string e))))
               (say "~:[FAIL~;ok  ~]  ~a~@[: ~a~]" good label note)
               (unless good (setf ok nil)))))
      (check "ssh client" (lambda () (uiop:run-program '("ssh" "-V") :ignore-error-status nil :error-output nil) t))
      (check "RunPod API key" (lambda () (runpod-key) t))
      (check "RunPod account" (lambda ()
                                (let ((b (jget (account-balance) "balanceAmount")))
                                  (values (and b (> b 1.5)) (format nil "balance $~,2f~:[ (one hour of GPU needs about $1.40)~;~]" (or b 0) (and b (> b 1.5)))))))
      (check "card" (lambda () (values t (getf config :gpu-id))))
      (when (anywhere-p config)
        (check "storage" (lambda () (values t "none; any datacenter, fresh build and download each session"))))
      (unless (anywhere-p config)
       (check "datacenter chosen" (lambda () (values (and (getf config :datacenter) t) (or (getf config :datacenter) "run: oq init"))))
       (check "storage volume" (lambda ()
                                (let ((id (getf config :volume-id)))
                                  (unless id (return-from doctor (progn (say "FAIL  storage volume: run: oq init") nil)))
                                  (let ((v (find id (list-volumes) :key (lambda (v) (jget v "id")) :test #'equal)))
                                    (values (and v t) (if v (format nil "~a, ~d GB in ~a" id (jget v "size") (jget v "dataCenter"))
                                                          (format nil "~a no longer exists" id))))))))
      (check "engine profiles" (lambda () (values (and (engine-names) t) (format nil "~{~a~^, ~}" (engine-names)))))
      ;; Other sessions' pods are not a fault, so this never fails; it is here so a forgotten
      ;; pod is seen.
      (check "pods from this tool" (lambda ()
                                     (let ((pods (live-tool-pods)) (own (getf (read-state) :pod-id)))
                                       (values t (if pods
                                                     (format nil "~{~a~^, ~}"
                                                             (mapcar (lambda (p)
                                                                       (format nil "~a~:[ (not this session's; oq down --all ends it)~; (this session)~]"
                                                                               (describe-pod p) (equal (jget p "id") own)))
                                                                     pods))
                                                     "none"))))))
    (say (if ok "~%Everything needed is in place." "~%Fix the first FAIL above."))
    ok))

;;; clingon wiring

(defun flag (name description &optional short)
  (clingon:make-option :flag :description description :long-name name :short-name short
                             :key (intern (string-upcase name) :keyword)))

(defun text-option (name description)
  (clingon:make-option :string :description description :long-name name
                               :key (intern (string-upcase name) :keyword)))

(defun set-setting (arguments)
  "oq set gpu <name> | oq set anywhere yes|no"
  (destructuring-bind (&optional what value &rest more) arguments
    (cond ((or more (null value))
           (fail "Usage: oq set gpu \"<name>\"   or   oq set anywhere yes|no"))
          ((string-equal what "gpu")
           (let ((id (resolve-gpu value (load-config))))
             (set-config :gpu-id id)
             (say "oq now rents: ~a" id)))
          ((string-equal what "anywhere")
           (let ((on (cond ((member value '("yes" "y" "on" "true") :test #'string-equal) t)
                           ((member value '("no" "n" "off" "false") :test #'string-equal) nil)
                           (t (fail "anywhere is yes or no, not ~s." value)))))
             (set-config :anywhere on)
             (say (if on
                      "oq now rents in whichever datacenter has stock, with no storage volume. Any volume you already have is kept, and still bills, until you delete it in the RunPod console."
                      "oq now rents only beside its storage volume. Run oq init if you have not chosen one."))))
          (t (fail "~s is not a setting. Settings: gpu, anywhere." what)))))

(defmacro defcommand (name description (&key options usage) &body body)
  "A subcommand whose handler runs BODY with CMD bound and returns its value as success."
  `(clingon:make-command
    :name ,name :description ,description :usage ,usage :options (list ,@options)
    :handler (lambda (cmd) (declare (ignorable cmd)) ,@body)))

(defun wrapper-text () (read-file (share-file "share/wrapper.sh")))

(defun parse-up-arguments (arguments)
  "ARGUMENTS are [engine] [hours] in either order. Returns engine name or NIL, hours or NIL."
  (let (engine hours)
    (dolist (a arguments)
      (let ((number (ignore-errors (let ((*read-eval* nil)) (read-from-string a)))))
        (cond ((and (realp number) (plusp number)) (setf hours number))
              ((member a (engine-names) :test #'string=) (setf engine a))
              (t (fail "~s is neither an engine (~{~a~^, ~}) nor a number of hours." a (engine-names))))))
    (values engine hours)))

(defun app ()
  (clingon:make-command
   :name "oq"
   :description "Rent an RTX 5090, put an abliterated Qwen4-35B-A3B on it, and give it back."
   :version (asdf:component-version (asdf:find-system "one-click-qwen"))
   :handler (lambda (cmd) (clingon:print-usage cmd t))
   :sub-commands
   (list
    (defcommand "init" "First-run setup: API key, datacenter, storage volume." () (init))
    (defcommand "doctor" "Check every prerequisite." () (unless (doctor) (uiop:quit 1)))
    (defcommand "find" "Show where the GPU can be rented now."
        (:usage "[--all] [--gpu NAME] [--log]"
         :options ((flag "log" "append the result to a log in the data directory")
                   (flag "all" "list every card with 32 GB of VRAM or more instead")
                   (text-option "gpu" "look at this card instead of the configured one")))
      (let ((config (load-config)))
        (when (clingon:getopt cmd :gpu)
          (setf (getf config :gpu-id) (resolve-gpu (clingon:getopt cmd :gpu) config)))
        (if (clingon:getopt cmd :all)
            (print-gpus config)
            (print-stock config :log (clingon:getopt cmd :log)))))
    (defcommand "set" "Change a setting: oq set gpu \"RTX PRO 6000\", oq set anywhere yes"
        (:usage "gpu <name> | anywhere yes|no")
      (set-setting (clingon:command-arguments cmd)))
    (defcommand "up" "Rent the pod, start the engine, hold the tunnel. Ctrl-C ends it."
        (:usage "[qwengine|strata] [hours] [--long] [--yes] [--wait] [--debug] [--gpu NAME] [--anywhere]"
         :options ((flag "yes" "really create the pod and start paying for it" #\y)
                   (flag "long" "this session: a 4-hour window instead of the usual one" #\l)
                   (flag "wait" "if there is no GPU right now, keep trying until there is" #\w)
                   (flag "debug" "if the engine fails, keep the pod instead of ending it" #\d)
                   (flag "anywhere" "this session: no storage volume, whichever datacenter has stock" #\a)
                   (text-option "gpu" "this session: rent this card instead of the configured one")))
      (multiple-value-bind (engine hours) (parse-up-arguments (clingon:command-arguments cmd))
        ;; An explicit number of hours wins over --long.
        (up engine :hours (or hours (and (clingon:getopt cmd :long) 4)) :yes (clingon:getopt cmd :yes)
                   :wait (clingon:getopt cmd :wait) :debug (clingon:getopt cmd :debug)
                   :gpu (clingon:getopt cmd :gpu) :anywhere (clingon:getopt cmd :anywhere))))
    (defcommand "exec" "Run a command in the pod, e.g. oq exec nvidia-smi"
        (:usage "<command> [arguments ...]   (put -- first if an argument starts with a dash)")
      (unless (pod-exec (clingon:command-arguments cmd)) (uiop:quit 1)))
    (defcommand "retry" "Send the engine scripts to the pod again and restart the engine." () (retry))
    (defcommand "status" "Pods from this tool, their age and cost so far." () (status))
    (defcommand "logs" "The pod's startup and server log." () (logs))
    (defcommand "down" "Terminate this session's pod and stop the spend."
        (:options ((flag "yes" "accepted for symmetry; down never asks" #\y)
                   (flag "all" "end every pod this tool created, not only this session's")))
      (down :all (clingon:getopt cmd :all)))
    (defcommand "smoke" "List models, stream a reply, make a tool call." () (unless (smoke) (uiop:quit 1)))
    (defcommand "ctxtest" "Fill the context window; check recall and speed."
        (:usage "[tokens ...]")
      (unless (ctxtest :sizes (mapcar #'parse-integer (clingon:command-arguments cmd)))
        (uiop:quit 1)))
    (defcommand "opencode" "Print, or write, the opencode provider entry."
        (:options ((flag "write" "merge it into the opencode config")))
      (opencode-command :write (clingon:getopt cmd :write)))
    (defcommand "wrapper" "Print the small shell script that runs this container as `oq`." ()
      (write-string (wrapper-text))))))

(defun main (arguments)
  "Run the command line with ARGUMENTS (a list of strings). Returns normally; errors are signalled."
  (clingon:run (app) arguments))

(defun toplevel ()
  "Entry point of the built program."
  (setf *random-state* (make-random-state t))
  (handler-case (main (uiop:command-line-arguments))
    (oq-error (e)
      (format *error-output* "~&oq: ~a~%" e)
      (uiop:quit 1))
    (sb-sys:interactive-interrupt ()
      (format *error-output* "~&Interrupted.~%")
      (uiop:quit 130))))

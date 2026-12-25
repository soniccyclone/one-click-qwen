(in-package :oq)

;;; Where things live. Everything the tool remembers is in one directory: /data in the
;;; container (a named volume), ~/.local/share/oq when run from a checkout.

(defun data-dir ()
  (uiop:ensure-directory-pathname
   (or (getenv "OQ_DATA")
       (merge-pathnames ".local/share/oq/" (user-homedir-pathname)))))

(defun data-file (name)
  (merge-pathnames name (data-dir)))

(defun share-dir ()
  "Directory holding engines/, pod/ and share/: OQ_SHARE in the image, the checkout otherwise."
  (uiop:ensure-directory-pathname
   (or (getenv "OQ_SHARE")
       (asdf:system-source-directory "one-click-qwen"))))

(defun share-file (name)
  (merge-pathnames name (share-dir)))

(defparameter *defaults*
  '(:gpu-id "NVIDIA GeForce RTX 5090"
    :cloud "SECURE"
    :min-ram-gb 64
    :volume-gb 100
    :volume-name "oq-models"
    :window-hours 2
    :idle-minutes 30
    :engine "qwengine"
    :local-port 8004
    :datacenter nil
    :volume-id nil
    ;; True: no storage volume, any datacenter; each session builds and downloads afresh.
    :anywhere nil
    ;; Container disk when there is no volume: the model, the toolkit and the build live on it.
    :anywhere-disk-gb 120)
  "Settings and their defaults. config.sexp in the data directory overrides them.")

;; The port the model server listens on inside the pod. The local port can differ.
(defun engine-port () (parse-integer (getenv "OQ_ENGINE_PORT" "8004")))

(defun local-port (config)
  "The port on this machine the session's tunnel listens on. OQ_LOCAL_PORT lets a second
session, run with its own OQ_DATA, sit beside the first."
  (let ((env (getenv "OQ_LOCAL_PORT")))
    (if env (parse-integer env) (getf config :local-port))))

(defun read-sexp-file (path)
  "Read one form from PATH as data. Nothing in the file is evaluated."
  (with-open-file (in path)
    (let ((*read-eval* nil))
      (read in))))

(defun load-config ()
  (let ((file (data-file "config.sexp"))
        (config (copy-list *defaults*)))
    (when (probe-file file)
      (loop for (k v) on (read-sexp-file file) by #'cddr
            do (setf (getf config k) v)))
    config))

(defun save-config (config)
  (let ((file (data-file "config.sexp")))
    (ensure-directories-exist file)
    (with-open-file (out file :direction :output :if-exists :supersede)
      (let ((*print-case* :downcase))
        (format out ";; one-click-qwen settings. Edit by hand or with: oq init~%(~{~s ~s~^~% ~})~%" config)))
    file))

(defun config-value (config key)
  (getf config key))

(defun set-config (key value)
  (let ((config (load-config)))
    (setf (getf config key) value)
    (save-config config)
    config))

;;; Secrets: one file each, owner-only.

(defun secret-path (name) (data-file (format nil "secrets/~a" name)))

(defun read-secret (name)
  (let ((path (secret-path name)))
    (when (probe-file path)
      (string-trim '(#\Space #\Newline #\Return #\Tab) (read-file path)))))

(defun write-secret (name value)
  (write-private-file (secret-path name) value))

(defun runpod-key ()
  "The RunPod API key: RUNPOD_API_KEY in the environment wins, then the stored one."
  (or (getenv "RUNPOD_API_KEY")
      (read-secret "runpod.key")
      (fail "No RunPod API key. Run: oq init   (or set RUNPOD_API_KEY)")))

(defun engine-api-key ()
  "The key clients send to the model server. Made once and kept, so client configs stay valid."
  (or (read-secret "engine.key")
      (let ((key (random-hex 24)))
        (write-secret "engine.key" key)
        key)))

;;; Session state: which pod is ours right now.

(defun read-state ()
  (let ((file (data-file "state.sexp")))
    (when (probe-file file) (read-sexp-file file))))

(defun write-state (plist)
  (let ((file (data-file "state.sexp")))
    (ensure-directories-exist file)
    (with-open-file (out file :direction :output :if-exists :supersede)
      (let ((*print-case* :downcase)) (prin1 plist out)))))

(defun clear-state ()
  (let ((file (data-file "state.sexp")))
    (when (probe-file file) (delete-file file))))

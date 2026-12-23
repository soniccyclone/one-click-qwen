(in-package :oq)

;;; Engine profiles. Each is a directory under engines/ with profile.sexp (data, never
;;; evaluated), install.sh and serve.sh. Nothing in a profile mentions RunPod.

(defun engine-names ()
  (sort (mapcar (lambda (dir) (car (last (pathname-directory dir))))
                (uiop:subdirectories (share-file "engines/")))
        #'string<))

(defun engine-dir (name)
  (share-file (format nil "engines/~a/" name)))

(defun load-engine (name)
  (let ((file (merge-pathnames "profile.sexp" (engine-dir name))))
    (unless (probe-file file)
      (fail "Unknown engine ~s. Available: ~{~a~^, ~}" name (engine-names)))
    (read-sexp-file file)))

(defun engine-script (name script)
  (read-file (merge-pathnames script (engine-dir name))))

(defun opencode-model-id (profile)
  "The name this engine's model gets in opencode, e.g. qwen4-qwengine-256k."
  (getf profile :client-model))

;;; The pod request

(defparameter *pod-command*
  "mkdir -p /opt/oq && printf %s \"$OQ_BOOTSTRAP_B64\" | base64 -d > /opt/oq/bootstrap.sh && exec bash /opt/oq/bootstrap.sh"
  "What the pod runs: unpack the bootstrap script from its environment and hand over to it.")

(defun pod-env (profile &key api-key public-key deadline idle-minutes port fail-hold (storage "volume"))
  (let ((env (obj "OQ_ENGINE" (getf profile :name)
                  "OQ_API_KEY" api-key
                  "OQ_PORT" (princ-to-string port)
                  "OQ_CONTEXT" (princ-to-string (getf profile :context))
                  "OQ_SSH_PUBKEY" public-key
                  "OQ_DEADLINE" (princ-to-string (unix-time deadline))
                  "OQ_IDLE_MINUTES" (princ-to-string idle-minutes)
                  "OQ_STORAGE" storage
                  ;; Seconds a pod whose engine failed stays up before it ends itself.
                  "OQ_FAIL_HOLD" (princ-to-string (or fail-hold 120))
                  ;; A stock image does not ask for the CUDA libraries; say so explicitly.
                  "NVIDIA_DRIVER_CAPABILITIES" "compute,utility"
                  "OQ_BOOTSTRAP_B64" (base64 (read-file (share-file "pod/bootstrap.sh")))
                  "OQ_INSTALL_B64" (base64 (engine-script (getf profile :name) "install.sh"))
                  "OQ_SERVE_B64" (base64 (engine-script (getf profile :name) "serve.sh")))))
    (loop for (k v) on (getf profile :env) by #'cddr
          do (setf (gethash k env) v))
    env))

(defun pod-request (profile config &key api-key public-key now hours debug)
  "The body for POST /pods. The pod ends itself at the deadline (its main process exits and
terminateOnExit removes it); stopAt, ten minutes later, is a second line of defence."
  (let* ((deadline (+ now (round (* hours 3600))))
         (name (format nil "oq-~a-~a" (getf profile :name) (unix-time now)))
         (anywhere (getf config :anywhere))
         (body (obj "name" name
                    "image" (getf profile :image)
                    "cloud" (getf config :cloud)
                    "gpu" (obj "id" (getf config :gpu-id)
                               "count" 1
                               "minRamPerGpu" (getf config :min-ram-gb))
                    "ports" (vector "22/tcp")
                    "entrypoint" (vector "/bin/bash" "-c")
                    "cmd" (vector *pod-command*))))
    ;; With a volume the pod must sit beside it. Without one, RunPod picks the datacenter
    ;; and everything lives on the pod's own disk, which goes when the pod does.
    (cond (anywhere
           (setf (gethash "disk" body) (max (getf profile :disk-gb) (getf config :anywhere-disk-gb))))
          (t
           (setf (gethash "dataCenterIds" body) (vector (getf config :datacenter))
                 (gethash "disk" body) (getf profile :disk-gb)
                 (gethash "mounts" body) (obj "network" (vector (obj "volumeId" (getf config :volume-id)
                                                                     "path" "/workspace"))))))
    (setf (gethash "env" body)
          (pod-env profile :api-key api-key :public-key public-key :deadline deadline
                                :storage (if anywhere "disk" "volume")
                                :idle-minutes (getf config :idle-minutes)
                                ;; --debug: a failed pod is kept for the whole session
                                :fail-hold (and debug (round (* hours 3600)))
                                :port (engine-port))
          (gethash "stopAt" body) (rfc3339 (+ deadline 600))
          (gethash "restarts" body) (obj "policy" "NEVER" "terminateOnExit" t))
    body))

(defun redact-request (body)
  "A copy of a pod request that is safe to print: secrets and embedded scripts are replaced."
  (let ((copy (from-json (to-json body))))
    (let ((env (jget copy "env")))
      (when env
        (dolist (k '("OQ_API_KEY"))
          (when (gethash k env) (setf (gethash k env) "<hidden>")))
        (dolist (k '("OQ_BOOTSTRAP_B64" "OQ_INSTALL_B64" "OQ_SERVE_B64"))
          (when (gethash k env)
            (setf (gethash k env) (format nil "<script, ~d bytes>" (length (gethash k env))))))))
    copy))

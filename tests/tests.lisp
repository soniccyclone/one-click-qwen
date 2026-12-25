(defpackage :oq/tests
  (:use :cl :fiveam)
  (:import-from :oq #:jget #:obj))
(in-package :oq/tests)

(def-suite oq :description "one-click-qwen: everything that can be checked without renting anything.")
(in-suite oq)

(defun fixture (name)
  (uiop:read-file-string
   (asdf:system-relative-pathname "one-click-qwen" (format nil "tests/fixtures/~a" name))))

(defvar *calls* nil "Requests the stub saw, newest first: (method url body).")

(defun stub (routes)
  "An *http* replacement. ROUTES is a list of (method url-substring reply-string [status]);
the first match answers."
  (lambda (method url headers body)
    (declare (ignore headers))
    (push (list method url body) *calls*)
    (let ((route (find-if (lambda (r) (and (eq (first r) method) (search (second r) url))) routes)))
      (if route
          (values (third route) (or (fourth route) 200))
          (values "{\"title\":\"Not Found\",\"status\":404,\"detail\":\"no stub\"}" 404)))))

(defmacro with-scratch ((&rest routes) &body body)
  "Run BODY with an empty data directory, a fake API key and stubbed HTTP."
  `(let* ((dir (uiop:ensure-directory-pathname
                (format nil "~aoq-test-~a/" (uiop:temporary-directory) (random 1000000000))))
          (*calls* nil)
          (oq::*http* (stub (list ,@routes))))
     (setf (uiop:getenv "OQ_DATA") (namestring dir)
           (uiop:getenv "RUNPOD_API_KEY") "test-key")
     (unwind-protect (progn ,@body)
       (uiop:delete-directory-tree dir :validate t :if-does-not-exist :ignore))))

(defun configured ()
  (oq::set-config :datacenter "EU-RO-1")
  (oq::set-config :volume-id "vol_test"))

(defun silently (thunk)
  (let ((*standard-output* (make-broadcast-stream))) (funcall thunk)))

;;; util

(test json-path
  (let ((j (oq::from-json "{\"a\":{\"b\":[10,{\"c\":null}]}}")))
    (is (= 10 (jget j "a" "b" 0)))
    (is (null (jget j "a" "b" 1 "c")))
    (is (null (jget j "a" "missing" "deeper")))))

(test timestamps
  (let ((ut (encode-universal-time 5 4 3 22 12 2026 0)))
    (is (string= "2026-12-22T03:04:05Z" (oq::rfc3339 ut)))
    (is (= ut (oq::parse-rfc3339 "2026-12-22T03:04:05Z")))
    (is (= 0 (oq::unix-time (encode-universal-time 0 0 0 1 1 1970 0))))))

;;; config

(test config-defaults-and-overrides
  (with-scratch ()
    (is (= 64 (getf (oq::load-config) :min-ram-gb)))
    (is (null (getf (oq::load-config) :datacenter)))
    (oq::set-config :datacenter "EU-RO-1")
    (is (string= "EU-RO-1" (getf (oq::load-config) :datacenter)))
    (is (= 100 (getf (oq::load-config) :volume-gb)))))

(test secrets-are-private-and-stable
  (with-scratch ()
    (let ((key (oq::engine-api-key)))
      (is (= 48 (length key)))
      (is (string= key (oq::engine-api-key)) "the engine key is made once and kept")
      (is (string= "600" (string-trim '(#\Newline)
                                      (uiop:run-program (list "stat" "-c" "%a" (namestring (oq::secret-path "engine.key")))
                                                        :output :string)))))))

(test config-file-is-never-evaluated
  (with-scratch ()
    (ensure-directories-exist (oq::data-file "config.sexp"))
    (with-open-file (out (oq::data-file "config.sexp") :direction :output)
      (write-string "(:datacenter #.(error \"evaluated\"))" out))
    (signals reader-error (oq::load-config))))

;;; RunPod client

(test api-errors-are-explained
  (with-scratch ((list :get "/pods" "{\"title\":\"Unauthorized\",\"status\":401,\"detail\":\"bad key\"}" 401))
    (handler-case (progn (oq::list-pods) (fail "expected an error"))
      (oq::api-error (e)
        (is (= 401 (oq::api-error-status e)))
        (is (search "API key" (princ-to-string e)))))))

(test only-our-pods-are-ours
  (with-scratch ((list :get "/pods" (fixture "pods.json")))
    (let ((pods (oq::our-pods)))
      (is (= 1 (length pods)))
      (is (string= "pod_abc123" (jget (first pods) "id"))))))

(test terminating-a-missing-pod-is-fine
  (with-scratch ()
    (is (eq t (oq::terminate-pod "pod_gone")))))

(test ssh-endpoint-comes-from-the-direct-block
  (multiple-value-bind (host port) (oq::pod-ssh-endpoint (oq::from-json (fixture "pod-running.json")))
    (is (string= "45.23.12.1" host))
    (is (= 43210 port)))
  (is (null (oq::pod-ssh-endpoint (oq::from-json "{\"ssh\":{\"direct\":null},\"runtime\":null}")))))

;;; find

(test stock-table
  (with-scratch ((list :get "minRamPerGpu=64" (fixture "gpus-with-ram.json"))
                 (list :get "/catalog/gpus" (fixture "gpus-any.json"))
                 (list :get "/catalog/datacenters" (fixture "datacenters.json")))
    (multiple-value-bind (rows price min-ram) (oq::stock-rows (oq::load-config))
      (is (= 3 (length rows)))
      (is (string= "EU-RO-1" (first (first rows))) "best stock with enough RAM sorts first")
      (is (equal '("EU-RO-1" "EUROPE" "MEDIUM" "HIGH") (subseq (first rows) 0 4)))
      (is (equal "NONE" (third (find "EU-SE-1" rows :key #'first :test #'string=)))
          "a datacenter with the GPU but not the RAM shows NONE")
      (is (null (fifth (find "EU-SE-1" rows :key #'first :test #'string=))) "no volumes there")
      (is (= 1.39d0 price))
      (is (= 92 min-ram)))
    (is (string= "MEDIUM" (oq::datacenter-stock (oq::load-config) "EU-RO-1")))
    (is (string= "NONE" (oq::datacenter-stock (oq::load-config) "US-TX-3")))))

;;; engines and the pod request

(test both-engines-load
  (is (equal '("qwengine" "strata") (oq::engine-names)))
  (is (= 262144 (getf (oq::load-engine "qwengine") :context)))
  (is (= 1048576 (getf (oq::load-engine "strata") :context)))
  (signals oq::oq-error (oq::load-engine "nope")))

(test pod-request-shape
  (with-scratch ()
    (configured)
    (let* ((now (encode-universal-time 0 0 12 22 12 2026 0))
           (body (oq::pod-request (oq::load-engine "strata") (oq::load-config)
                                  :api-key "sekrit" :public-key "ssh-ed25519 AAAA test" :now now :hours 2))
           (json (oq::from-json (oq::to-json body))))
      (is (string= "NVIDIA GeForce RTX 5090" (jget json "gpu" "id")))
      (is (= 64 (jget json "gpu" "minRamPerGpu")) "64 GB hosts are a requirement")
      (is (equalp #("EU-RO-1") (jget json "dataCenterIds")))
      (is (equalp #("22/tcp") (jget json "ports")) "only SSH is exposed; the model API never is")
      (is (string= "vol_test" (jget json "mounts" "network" 0 "volumeId")))
      (is (string= "/workspace" (jget json "mounts" "network" 0 "path")))
      (is (string= "NEVER" (jget json "restarts" "policy")))
      (is (eq t (jget json "restarts" "terminateOnExit")) "the pod removes itself when its main process exits")
      (is (string= "2026-12-22T14:10:00Z" (jget json "stopAt")) "stop time is ten minutes after the window")
      (is (string= (princ-to-string (oq::unix-time (+ now 7200))) (jget json "env" "OQ_DEADLINE")))
      (is (string= "1048576" (jget json "env" "OQ_CONTEXT")))
      (is (string= "qwen4-35b-a3b" (jget json "env" "FAMILY")) "profile settings reach the pod")
      (is (search "bootstrap" (cl-base64:base64-string-to-string (jget json "env" "OQ_BOOTSTRAP_B64"))))
      (is (< (length (oq::to-json body)) 102400) "RunPod rejects request bodies over 102,400 bytes"))))

(test pod-request-without-a-volume
  (with-scratch ()
    (configured)
    (let* ((config (append (list :anywhere t :gpu-id "NVIDIA RTX PRO 6000 Blackwell Server Edition")
                           (oq::load-config)))
           (body (oq::pod-request (oq::load-engine "qwengine") config
                                  :api-key "k" :public-key "ssh-ed25519 AAAA test"
                                  :now (get-universal-time) :hours 2 :debug t))
           (json (oq::from-json (oq::to-json body))))
      (is (null (nth-value 1 (gethash "mounts" json))) "no volume is attached")
      (is (null (nth-value 1 (gethash "dataCenterIds" json))) "RunPod chooses the datacenter")
      (is (= 120 (jget json "disk")) "the pod's own disk has to hold the model")
      (is (string= "disk" (jget json "env" "OQ_STORAGE")))
      (is (string= "NVIDIA RTX PRO 6000 Blackwell Server Edition" (jget json "gpu" "id")))
      (is (= 64 (jget json "gpu" "minRamPerGpu")))
      (is (string= "7200" (jget json "env" "OQ_FAIL_HOLD")) "--debug keeps a failed pod for the session")
      (is (eq t (jget json "restarts" "terminateOnExit")) "it still ends itself"))))

(test setup-is-not-needed-to-rent-anywhere
  (with-scratch ()
    (signals oq::oq-error (oq::require-setup (oq::load-config)))
    (finishes (oq::require-setup (append (list :anywhere t) (oq::load-config))))))

(test printed-requests-hide-secrets
  (with-scratch ()
    (configured)
    (let* ((body (oq::pod-request (oq::load-engine "qwengine") (oq::load-config)
                                  :api-key "sekrit-value" :public-key "ssh-ed25519 AAAA test"
                                  :now (get-universal-time) :hours 2))
           (printed (oq::to-json (oq::redact-request body))))
      (is (null (search "sekrit-value" printed)))
      (is (search "<hidden>" printed))
      (is (string= "sekrit-value" (gethash "OQ_API_KEY" (gethash "env" body))) "the real request is untouched"))))

;;; up

(test up-without-yes-creates-nothing
  (with-scratch ()
    (configured)
    (silently (lambda () (oq::up "qwengine")))
    (is (null *calls*) "a dry run makes no API calls at all")))

(test up-needs-setup
  (with-scratch ()
    (signals oq::oq-error (silently (lambda () (oq::up nil))))))

(test up-refuses-while-its-own-pod-is-alive
  (with-scratch ((list :get "/pods/pod_abc123" "{\"id\":\"pod_abc123\",\"status\":\"RUNNING\"}"))
    (configured)
    (oq::write-state (list :pod-id "pod_abc123" :engine "qwengine"))
    (signals oq::oq-error (silently (lambda () (oq::up "qwengine" :yes t))))
    (is (notany (lambda (call) (eq (first call) :post)) *calls*))))

(test another-sessions-pod-does-not-block-or-get-touched
  ;; pods.json lists a live oq- pod, but this session has no record of it.
  (with-scratch ((list :get "/pods" (fixture "pods.json")))
    (silently (lambda () (oq::refuse-if-pod-exists)))
    (silently (lambda () (oq::down)))
    (is (notany (lambda (call) (eq (first call) :delete)) *calls*))
    (signals oq::oq-error (oq::own-pod-id))))

(test a-dead-pod-on-record-is-forgotten
  (with-scratch ()                      ; every request answers 404
    (oq::write-state (list :pod-id "pod_gone" :engine "qwengine"))
    (is (null (oq::own-live-pod)))
    (is (null (oq::read-state)))))

(test up-stops-when-there-is-no-stock
  (with-scratch ((list :get "/pods" "{\"pods\":[]}")
                 (list :get "minRamPerGpu=64" (fixture "gpus-with-ram.json"))
                 (list :get "/catalog/gpus" (fixture "gpus-any.json"))
                 (list :get "/catalog/datacenters" (fixture "datacenters.json")))
    (oq::set-config :datacenter "US-TX-3")
    (oq::set-config :volume-id "vol_test")
    (signals oq::oq-error (silently (lambda () (oq::up "qwengine" :yes t))))
    (is (notany (lambda (call) (eq (first call) :post)) *calls*) "no pod is requested from an empty datacenter")))

(test up-arguments
  (is (equal '("strata" 4) (multiple-value-list (oq::parse-up-arguments '("strata" "4")))))
  (is (equal '("qwengine" 1.5) (multiple-value-list (oq::parse-up-arguments '("1.5" "qwengine")))))
  (is (equal '(nil nil) (multiple-value-list (oq::parse-up-arguments '()))))
  (signals oq::oq-error (oq::parse-up-arguments '("bogus")))
  (signals oq::oq-error (oq::parse-up-arguments '("#.(error)"))))

;;; ssh

(test tunnel-command
  (with-scratch ()
    (let ((cmd (oq::tunnel-command "45.23.12.1" 43210 8004 8004 :bind "0.0.0.0" :strict t)))
      (is (member "0.0.0.0:8004:127.0.0.1:8004" cmd :test #'string=))
      (is (member "StrictHostKeyChecking=yes" cmd :test #'string=))
      (is (member "root@45.23.12.1" cmd :test #'string=)))
    (oq::write-known-host "45.23.12.1" 43210 (format nil "ssh-ed25519 AAAAC3Nz root@pod~%"))
    (is (string= (format nil "[45.23.12.1]:43210 ssh-ed25519 AAAAC3Nz~%")
                 (uiop:read-file-string (oq::known-hosts-path))))))

;;; opencode

(test opencode-entry
  (with-scratch ()
    (let ((json (oq::from-json (oq::to-json (oq::opencode-config (oq::load-config))))))
      (is (= 262144 (jget json "providers" "oq" "models" "qwen4-qwengine-256k" "limit" "context")))
      (is (= 1048576 (jget json "providers" "oq" "models" "qwen4-strata-1m" "limit" "context")))
      (is (string= "http://127.0.0.1:8004/v1" (jget json "providers" "oq" "settings" "baseURL")))
      (is (string= "@ai-sdk/openai-compatible" (jget json "providers" "oq" "package"))
          "opencode's key is package; it rejects the entry without it")
      (is (string= "qwen4-35b-a3b" (jget json "providers" "oq" "models" "qwen4-qwengine-256k" "modelID"))
          "requests must carry the name the engine knows"))))

(test opencode-merge-keeps-what-was-there
  (let* ((base (oq::from-json "{\"model\":\"anthropic/x\",\"providers\":{\"other\":{\"a\":1}}}"))
         (merged (oq::merge-json base (oq::from-json "{\"providers\":{\"oq\":{\"b\":2}}}"))))
    (is (string= "anthropic/x" (jget merged "model")))
    (is (= 1 (jget merged "providers" "other" "a")))
    (is (= 2 (jget merged "providers" "oq" "b")))))

;;; context test pieces

(test haystack
  (let ((text (oq::build-haystack 1000 42 '(("the first vault" "111111" 0.05)
                                            ("the middle vault" "222222" 0.5)
                                            ("the last vault" "333333" 0.95)))))
    (is (< (search "111111" text) (search "222222" text) (search "333333" text)))
    (is (string= text (oq::build-haystack 1000 42 '(("the first vault" "111111" 0.05)
                                                    ("the middle vault" "222222" 0.5)
                                                    ("the last vault" "333333" 0.95))))
        "the same seed gives the same text")
    (is (string/= (subseq text 0 200) (subseq (oq::build-haystack 1000 43 '()) 0 200))
        "a different seed changes the very start, so nothing is served from a cached prefix")))

;;; the scripts that ship

(test wrapper-keeps-the-port-on-localhost
  (let ((text (oq::wrapper-text)))
    (is (search "127.0.0.1:$PORT:8004" text))
    (is (search "oq-data:/data" text))))

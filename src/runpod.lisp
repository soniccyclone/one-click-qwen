(in-package :oq)

;;; RunPod REST API v2. Shapes follow https://api.runpod.io/v2/openapi.json (read 2026-12-22).

(defparameter *runpod-url* "https://api.runpod.io/v2")

(defvar *http* nil
  "When set, a function (method url headers body) -> (values body-string status) used instead of
the network. Tests bind it.")

(define-condition api-error (oq-error)
  ((status :initarg :status :reader api-error-status)
   (code :initarg :code :initform nil :reader api-error-code)
   (detail :initarg :detail :initform nil :reader api-error-detail)))

(defun runpod-url () (getenv "OQ_RUNPOD_URL" *runpod-url*))

(defun url-encode (string)
  (with-output-to-string (out)
    (loop for octet across (sb-ext:string-to-octets string :external-format :utf-8)
          for char = (code-char octet)
          do (if (or (alphanumericp char) (find char "-_.~"))
                 (write-char char out)
                 (format out "%~2,'0X" octet)))))

(defun query-string (plist)
  (let ((pairs (loop for (k v) on plist by #'cddr
                     when v collect (format nil "~a=~a" k (url-encode (princ-to-string v))))))
    (if pairs (format nil "?~{~a~^&~}" pairs) "")))

(defun http-call (method url headers body)
  (if *http*
      (funcall *http* method url headers body)
      (handler-case
          ;; A hard limit on top of the socket timeouts: those did not fire on a stalled TLS
          ;; connection, which froze a running session while its tunnel was down. No pooled
          ;; connections either, so a dead one is never reused.
          (sb-ext:with-timeout 90
            (multiple-value-bind (response status)
                (dex:request url :method method :headers headers :content body
                                 :connect-timeout 20 :read-timeout 60 :force-string t
                                 :keep-alive nil :use-connection-pool nil)
              (values response status)))
        (sb-ext:timeout ()
          (fail "RunPod did not answer within 90 seconds (~a)." url))
        (dex:http-request-failed (e)
          (values (let ((b (dex:response-body e)))
                    (if (stringp b) b (and b (sb-ext:octets-to-string b :external-format :utf-8))))
                  (dex:response-status e)))
        (error (e)
          (fail "Could not reach RunPod at ~a: ~a" url e)))))

(defun api-error-message (status title detail errors)
  (case status
    (401 "RunPod rejected the API key (401). Check it with: oq doctor")
    (402 "RunPod says the account balance is too low (402). Add credit in the RunPod console.")
    (403 (format nil "The API key is not allowed to do this (403): ~a" (or detail title)))
    (429 "RunPod rate limit reached (429). Wait a minute and try again.")
    (t (format nil "RunPod API error ~a~@[ ~a~]~@[: ~a~]~@[ (~{~a~^; ~})~]"
               status title detail (and errors (coerce errors 'list))))))

(defun api (method path &key query body)
  "Call the API and return parsed JSON, or NIL for an empty reply. Signals API-ERROR on HTTP >= 400."
  (let ((url (format nil "~a~a~a" (runpod-url) path (query-string query)))
        (headers `(("Authorization" . ,(format nil "Bearer ~a" (runpod-key)))
                   ("Accept" . "application/json")
                   ,@(when body '(("Content-Type" . "application/json"))))))
    (multiple-value-bind (text status)
        (http-call method url headers (and body (to-json body)))
      (let ((json (and text (plusp (length text))
                       (ignore-errors (from-json text)))))
        (when (>= status 400)
          (error 'api-error
                 :status status
                 :code (jget json "code")
                 :detail (jget json "detail")
                 :message (api-error-message status (jget json "title") (jget json "detail")
                                             (jget json "errors"))))
        json))))

;;; Catalog

(defun gpu-availability (gpu-id &key (cloud "SECURE") min-ram-gb)
  "The catalog entry for GPU-ID with per-datacenter stock, or NIL when the catalog has no such GPU."
  (let ((reply (api :get "/catalog/gpus"
                    :query (list "include" "AVAILABILITY" "product" "POD" "cloud" cloud
                                 "minRamPerGpu" min-ram-gb))))
    (find gpu-id (coerce (or (jget reply "gpus") #()) 'list)
          :key (lambda (g) (jget g "id")) :test #'string=)))

(defun gpu-catalog (&key (cloud "SECURE") min-ram-gb)
  "Every GPU type with its stock right now."
  (coerce (or (jget (api :get "/catalog/gpus"
                         :query (list "include" "AVAILABILITY" "product" "POD" "cloud" cloud
                                      "minRamPerGpu" min-ram-gb))
                    "gpus")
              #())
          'list))

(defun list-datacenters ()
  (coerce (or (jget (api :get "/catalog/datacenters") "dataCenters") #()) 'list))

(defun account-balance ()
  (api :get "/billing/balance"))

;;; Pods

(defun list-pods ()
  (coerce (or (jget (api :get "/pods") "pods") #()) 'list))

(defun get-pod (id)
  (api :get (format nil "/pods/~a" id)))

(defun create-pod (body)
  (api :post "/pods" :body body))

(defun terminate-pod (id)
  "Terminate pod ID. A pod that is already gone counts as terminated."
  (handler-case (progn (api :delete (format nil "/pods/~a" id)) t)
    (api-error (e)
      (if (= (api-error-status e) 404) t (error e)))))

(defun exec-in-pod (id command &key (timeout-seconds 20))
  "Run COMMAND (a list of strings) in the pod through RunPod's API. Returns the parsed result."
  (api :post (format nil "/pods/~a/exec" id)
       :body (obj "command" (coerce command 'vector) "timeoutSeconds" timeout-seconds)))

(defun our-pod-p (pod)
  "Pods this tool made are named oq-..."
  (let ((name (jget pod "name")))
    (and name (>= (length name) 3) (string= "oq-" name :end2 3))))

(defun our-pods ()
  (remove-if-not #'our-pod-p (list-pods)))

;;; Network volumes

(defun list-volumes ()
  (coerce (or (jget (api :get "/network-volumes") "networkVolumes") #()) 'list))

(defun create-volume (name size-gb datacenter)
  (api :post "/network-volumes"
       :body (obj "name" name "size" size-gb "dataCenter" datacenter)))

(in-package :oq)

;;; Where can the GPU be rented right now?

(defun stock-rows (config)
  "One row per datacenter that offers the GPU: (id region with-ram any volume-types price-per-gb)."
  (let* ((gpu-id (getf config :gpu-id))
         (cloud (getf config :cloud))
         (ram (getf config :min-ram-gb))
         (with-ram (gpu-availability gpu-id :cloud cloud :min-ram-gb ram))
         (any (gpu-availability gpu-id :cloud cloud))
         (centers (list-datacenters))
         (table (make-hash-table :test 'equal)))
    (unless (or with-ram any)
      (fail "RunPod's catalog has no GPU called ~s." gpu-id))
    (flet ((note (entry slot)
             (loop for dc across (or (jget entry "dataCenters") #())
                   do (setf (getf (gethash (jget dc "id") table) slot) (jget dc "availability")))))
      (note any :any)
      (note with-ram :with-ram))
    (values
     (sort
      (loop for id being the hash-keys of table using (hash-value seen)
            for dc = (find id centers :key (lambda (d) (jget d "id")) :test #'string=)
            collect (list id
                          (or (jget dc "region") "?")
                          (or (getf seen :with-ram) "NONE")
                          (or (getf seen :any) "NONE")
                          (coerce (or (jget dc "networkVolumeTypes") #()) 'list)
                          (jget dc "networkVolumePrice" "standardPerGbMonth")))
      #'> :key (lambda (row) (availability-rank (third row))))
     (jget (or with-ram any) "price" (string-downcase cloud))
     (jget with-ram "minRam")
     (length centers))))

(defun availability-rank (word)
  (or (position word '("NONE" "LOW" "MEDIUM" "HIGH") :test #'string=) 0))

(defun print-stock (config &key log)
  (multiple-value-bind (rows price min-ram center-count) (stock-rows config)
    (let ((ram (getf config :min-ram-gb)))
      (say "~a on ~a cloud~@[, $~,2f/hour list price~]" (getf config :gpu-id) (getf config :cloud) price)
      (print-table
       (list "DATACENTER" "REGION" (format nil "WITH ~dGB RAM" ram) "ANY HOST" "VOLUMES" "$/GB/MONTH")
       (loop for (id region with-ram any volumes gb-price) in rows
             collect (list id region with-ram any
                           (if volumes (format nil "~{~(~a~)~^,~}" volumes) "none")
                           (if gb-price (format nil "~,2f" gb-price) "-"))))
      (when (> center-count (length rows))
        (say "~d other datacenter~:p ~:*~[have~;has~:;have~] none right now and ~:*~[are~;is~:;are~] not listed."
             (- center-count (length rows))))
      (when rows
        (say "This is stock at this moment. LOW can be gone a minute later; run oq find --log a few times to see what lasts."))
      (when min-ram
        (say "Smallest matching host has ~d GB of system RAM." min-ram))
      (when (notany (lambda (row) (plusp (availability-rank (third row)))) rows)
        (say "No datacenter has this GPU on a host with ~d GB of RAM right now." ram))
      (when log
        (let ((file (data-file "stock.log")))
          (ensure-directories-exist file)
          (with-open-file (out file :direction :output :if-exists :append :if-does-not-exist :create)
            (dolist (row rows)
              (format out "~a ~a with-ram=~a any=~a~%" (rfc3339 (get-universal-time))
                      (first row) (third row) (fourth row))))
          (say "Logged to ~a" (namestring file)))))
    rows))

(defun datacenter-stock (config datacenter)
  "Availability word for the configured GPU and RAM in DATACENTER."
  (let ((row (find datacenter (stock-rows config) :key #'first :test #'string=)))
    (if row (third row) "NONE")))

(defun anywhere-p (config) (and (getf config :anywhere) t))

(defun place-name (config)
  (if (anywhere-p config) "any datacenter" (getf config :datacenter)))

(defun current-stock (config)
  "Availability word for the configured GPU where this config would rent it."
  (if (anywhere-p config)
      (or (jget (gpu-availability (getf config :gpu-id) :cloud (getf config :cloud)
                                                        :min-ram-gb (getf config :min-ram-gb))
                "availability")
          "NONE")
      (datacenter-stock config (getf config :datacenter))))

;;; Which card

(defun resolve-gpu (text config)
  "The catalog id for TEXT, which may be an id (NVIDIA GeForce RTX 5090) or a name (RTX 5090)."
  (let* ((gpus (gpu-catalog :cloud (getf config :cloud) :min-ram-gb (getf config :min-ram-gb)))
         (hit (or (find text gpus :key (lambda (g) (jget g "id")) :test #'string-equal)
                  (find text gpus :key (lambda (g) (jget g "name")) :test #'string-equal))))
    (unless hit
      (fail "RunPod has no GPU called ~s. See the names with: oq find --all" text))
    (jget hit "id")))

(defun print-gpus (config &key (min-vram 32))
  "Every card with at least MIN-VRAM GB, cheapest first, with stock right now."
  (let ((gpus (sort (remove-if (lambda (g) (< (or (jget g "memory") 0) min-vram))
                               (gpu-catalog :cloud (getf config :cloud) :min-ram-gb (getf config :min-ram-gb)))
                    #'< :key (lambda (g) (or (jget g "price" (string-downcase (getf config :cloud))) 999)))))
    (say "Cards with ~d GB of VRAM or more on hosts with ~d GB of RAM, ~a cloud, right now:"
         min-vram (getf config :min-ram-gb) (getf config :cloud))
    (print-table
     (list "NAME" "VRAM" "$/HOUR" "STOCK" "DATACENTERS WITH STOCK")
     (loop for g in gpus
           for centers = (coerce (or (jget g "dataCenters") #()) 'list)
           collect (list (format nil "~a~:[~; *~]" (jget g "name") (equal (jget g "id") (getf config :gpu-id)))
                         (format nil "~d GB" (jget g "memory"))
                         (format nil "~,2f" (jget g "price" (string-downcase (getf config :cloud))))
                         (or (jget g "availability") "NONE")
                         (if centers
                             (format nil "~{~a~^ ~}" (mapcar (lambda (d) (jget d "id")) centers))
                             "-"))))
    (say "* is the card oq is set to. Change it with: oq set gpu \"<name>\"")
    (say "The engines are tuned and their published speeds measured on the RTX 5090; other cards are untested.")))

;; qwengine: the fastest short turns, 256K context.
(:name "qwengine"
 :description "Qwen4-35B-A3B abliterated, qwengine, 256K context"
 :client-model "qwen4-qwengine-256k"
 ;; the name qwengine's API answers to
 :server-model "qwen4-35b-a3b"
 :context 262144
 :max-output 32768
 :ctxtest-sizes (200000 250000)
 ;; A plain Ubuntu image: install.sh adds the compiler, and qwengine brings its own CUDA toolkit.
 :image "ubuntu:24.04"
 :disk-gb 40
 :env ("QWENGINE_COMMIT" "9ebc60fed2468f26c6f17504699d852be572229b"
       "QWENGINE_KV" "k8v8"
       "QWENGINE_PREFILL_CHUNK" "4096"))

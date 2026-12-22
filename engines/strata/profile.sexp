;; Strata: the model's full native 1M context, at about half the short-turn speed.
(:name "strata"
 :description "Qwen4-35B-A3B abliterated, Strata, 1M context"
 :client-model "qwen4-strata-1m"
 :context 1048576
 :max-output 32768
 :ctxtest-sizes (200000 635000 1000000)
 ;; Strata's own image; its entrypoint downloads and prepares the model on first start.
 :image "ghcr.io/niko1221/strata:0.2.38-cuda13"
 :disk-gb 40
 :env ("FAMILY" "qwen4-35b-a3b"
       "MODEL" "GSQ-RCO-IQ3_XXS-abliterated"
       "KV" "int8"
       "DRAFTING" "dflash2"
       "VISION" "off"
       "PARALLEL" "1"))

{
  fetchurl,
  linkFarm,
}: let
  # SC117's abliterated Qwen4-35B-A3B at a fixed revision: Unsloth's
  # UD-Q8_K_XL with 78 middle-layer tensors abliterated, every other tensor
  # unchanged. Hugging Face's LFS object id is the file's SHA-256, so each
  # shard is pinned as is.
  repo = "https://huggingface.co/SC117/Qwen4-35B-A3B-abliterated-UD-GGUF/resolve/adc42b50ad912f36717a5c8836bd1922a18caac7";
  shard = name: sha256: {
    inherit name;
    path = fetchurl {
      url = "${repo}/UD-Q8_K_XL/${name}";
      inherit name sha256;
    };
  };
in
  # llama.cpp opens the first shard and finds the second beside it.
  linkFarm "qwen4-35b-a3b-abliterated-ud-q8-k-xl" [
    (shard "Qwen4-35B-A3B-abliterated-UD-Q8_K_XL-00001-of-00002.gguf" "547cc05a95fef0ba62db3e4fb516025509f27e09ee9f6f86fd031a3841ecd967")
    (shard "Qwen4-35B-A3B-abliterated-UD-Q8_K_XL-00002-of-00002.gguf" "537fac733dd303202d4d13e517fd27eb0726b4e6452a45ae6540fa5db067ba0e")
  ]

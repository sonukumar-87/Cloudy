# Local recognition

Cloudy uses [NVIDIA Parakeet TDT 0.6B v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3), © NVIDIA, under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). [istupakov’s ONNX conversion](https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx/tree/36f28a2de19134f6ff12d6fe9da639041b92ae7f) supplies the int8 quantized encoder and joint decoder, vocabulary and configuration. Cloudy leaves those files unchanged. Local dependencies are pinned in requirements.txt and installed separately. This project is unaffiliated with NVIDIA or its contributors.

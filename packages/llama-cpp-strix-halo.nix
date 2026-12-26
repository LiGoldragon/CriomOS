{ inputs, system, ... }:
# Export the same overlayed Vulkan package as the host's LLM module.
inputs.criomos-home.legacyPackages.${system}.llama-cpp-vulkan

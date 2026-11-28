package omegpu

import vk "vendor:vulkan"

@(private = "file")
SHADER_SPIRV :: #load("../../build/shaders/shader.spv", []u32)

@(private)
shader_load_module :: proc(device: ^Device) -> (vk.ShaderModule, bool) {
	spirv := SHADER_SPIRV
	module_info := vk.ShaderModuleCreateInfo {
		sType    = .SHADER_MODULE_CREATE_INFO,
		codeSize = len(spirv) * size_of(u32),
		pCode    = cast(^u32)raw_data(spirv),
	}

	module: vk.ShaderModule
	result := vk.CreateShaderModule(device.handle, &module_info, nil, &module)
	if !device_vulkan_ok(result, "vkCreateshaderModule") {
		return 0, false
	}

	return module, true
}

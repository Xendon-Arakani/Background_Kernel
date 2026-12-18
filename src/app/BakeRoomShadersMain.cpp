#include <d3dcompiler.h>
#include <wrl/client.h>

#include <filesystem>
#include <fstream>
#include <iostream>

int wmain(const int argc, wchar_t** argv)
{
    if (argc != 3) return 2;
    std::ofstream output(std::filesystem::path{argv[2]}, std::ios::binary);
    if (!output) return 1;
    output << "#pragma once\nnamespace bk::render::room_shaders\n{\n";
    const struct { const char* entry; const char* profile; } shaders[]{
        {"LineBudgetCS", "cs_5_1"},
        {"DirectCS", "cs_5_1"},
        {"BounceStepCS", "cs_5_1"},
        {"GatherCS", "cs_5_1"},
        {"FullscreenVS", "vs_5_1"},
        {"ScenePS", "ps_5_1"}
    };
    for (const auto& shader : shaders)
    {
        Microsoft::WRL::ComPtr<ID3DBlob> code, errors;
        const HRESULT result = D3DCompileFromFile(argv[1], nullptr, nullptr,
            shader.entry, shader.profile,
            D3DCOMPILE_ENABLE_STRICTNESS | D3DCOMPILE_OPTIMIZATION_LEVEL3,
            0, &code, &errors);
        if (FAILED(result))
        {
            std::cerr << "Room shader " << shader.entry << " failed: " << result << '\n';
            if (errors) std::cerr << static_cast<const char*>(errors->GetBufferPointer());
            return 1;
        }
        const auto* bytes = static_cast<const unsigned char*>(code->GetBufferPointer());
        output << "    inline constexpr unsigned char " << shader.entry << "[] = {";
        for (std::size_t i = 0; i < code->GetBufferSize(); ++i)
        {
            if (i % 24 == 0) output << "\n        ";
            output << static_cast<unsigned int>(bytes[i]) << ',';
        }
        output << "\n    };\n";
    }
    output << "}\n";
    output.close();
    return output ? 0 : 1;
}

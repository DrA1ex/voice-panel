#include <llama.h>

#include <algorithm>
#include <cstdint>
#include <unistd.h>
#include <iostream>
#include <memory>
#include <string>
#include <vector>

// Isolated from whisper.cpp's separately linked ggml version. A model stays
// loaded while the parent keeps the private socket open. Each request creates
// its own context and sampler, never retaining any previous transcript.
static bool generate(llama_model * model, const std::string & prompt, std::string & result, pid_t parent) {
    auto vocab = llama_model_get_vocab(model);
    constexpr int context_size = 4096;
    constexpr int max_generated = 2048;
    std::vector<llama_token> tokens(context_size);
    int count = llama_tokenize(vocab, prompt.data(), (int) prompt.size(),
                               tokens.data(), (int) tokens.size(), false, true);
    if (count <= 0 || count >= context_size - 1) {
        return false;
    }

    auto context_params = llama_context_default_params();
    context_params.n_ctx = context_size;
    context_params.n_batch = 512;
    context_params.n_ubatch = 512;
    context_params.n_threads = 4;
    context_params.n_threads_batch = 4;
    context_params.no_perf = true;
    std::unique_ptr<llama_context, decltype(&llama_free)> context(
        llama_init_from_model(model, context_params), llama_free);
    if (!context) {
        return false;
    }
    for (int offset = 0; offset < count; offset += 512) {
        if (getppid() != parent) {
            return false;
        }
        int batch = std::min(512, count - offset);
        if (llama_decode(context.get(), llama_batch_get_one(tokens.data() + offset, batch)) != 0) {
            return false;
        }
    }

    std::unique_ptr<llama_sampler, decltype(&llama_sampler_free)> sampler(
        llama_sampler_init_greedy(), llama_sampler_free);
    if (!sampler) {
        return false;
    }
    int limit = std::min(max_generated, context_size - count);
    for (int i = 0; i < limit; ++i) {
        if (getppid() != parent) {
            return false;
        }
        llama_token token = llama_sampler_sample(sampler.get(), context.get(), -1);
        if (llama_vocab_is_eog(vocab, token)) {
            return !result.empty();
        }
        if (llama_vocab_is_control(vocab, token)) {
            return false;
        }
        char piece[4096];
        int bytes = llama_token_to_piece(vocab, token, piece, sizeof(piece), 0, true);
        if (bytes < 0 || result.size() + (size_t) bytes > 8192) {
            return false;
        }
        result.append(piece, (size_t) bytes);
        if (llama_decode(context.get(), llama_batch_get_one(&token, 1)) != 0) {
            return false;
        }
    }
    // Never return a truncated result as successful.
    return false;
}


// Frame format: four-byte unsigned big-endian size followed by UTF-8 bytes.
static bool read_prompt(std::string & prompt) {
    unsigned char header[4];
    if (!std::cin.read((char *) header, sizeof(header))) {
        return false;
    }
    uint32_t size = ((uint32_t) header[0] << 24) | ((uint32_t) header[1] << 16)
        | ((uint32_t) header[2] << 8) | header[3];
    if (size == 0 || size > 16384) {
        return false;
    }
    prompt.resize(size);
    return (bool) std::cin.read(prompt.data(), size);
}

static bool write_result(const std::string & result) {
    uint32_t size = (uint32_t) result.size();
    unsigned char header[4] = {
        (unsigned char) (size >> 24), (unsigned char) (size >> 16),
        (unsigned char) (size >> 8), (unsigned char) size,
    };
    std::cout.write((const char *) header, sizeof(header));
    std::cout.write(result.data(), (std::streamsize) result.size());
    std::cout.flush();
    return std::cout.good();
}

int main(int argc, char **argv) {
    if (argc != 2) {
        return 2;
    }
    pid_t parent = getppid();
    if (parent == 1) {
        return 2;
    }
    llama_log_set([](enum ggml_log_level, const char *, void *) {}, nullptr);
    llama_backend_init();
    auto model_params = llama_model_default_params();
#if defined(__aarch64__) || defined(__arm64__)
    model_params.n_gpu_layers = 999;
#else
    model_params.n_gpu_layers = 0;
#endif
    std::unique_ptr<llama_model, decltype(&llama_model_free)> model(
        llama_model_load_from_file(argv[1], model_params), llama_model_free);
    if (!model || getppid() != parent) {
        return 3;
    }
    for (;;) {
        std::string prompt, result;
        if (!read_prompt(prompt)) {
            return std::cin.eof() ? 0 : 4;
        }
        if (getppid() != parent || !generate(model.get(), prompt, result, parent)) {
            return 4;
        }
        if (!write_result(result)) {
            return 5;
        }
    }
}

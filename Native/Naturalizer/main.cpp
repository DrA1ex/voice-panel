#include <llama.h>

#include <algorithm>
#include <iostream>
#include <memory>
#include <string>
#include <vector>

// Isolated from whisper.cpp's separately linked ggml version.
// The parent owns the deadline, cancellation and process reaping.
int main(int argc, char **argv) {
    if (argc != 2) {
        return 2;
    }
    std::string prompt;
    char input[4096];
    while (std::cin.read(input, sizeof(input)) || std::cin.gcount() > 0) {
        prompt.append(input, (size_t) std::cin.gcount());
        if (prompt.size() > 16384) {
            return 2;
        }
    }
    if (prompt.empty() || !std::cin.eof()) {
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
    if (!model) {
        return 3;
    }
    auto vocab = llama_model_get_vocab(model.get());
    constexpr int context_size = 4096;
    constexpr int max_generated = 2048;
    std::vector<llama_token> tokens(context_size);
    int count = llama_tokenize(vocab, prompt.data(), (int) prompt.size(),
                               tokens.data(), (int) tokens.size(), false, true);
    if (count <= 0 || count >= context_size - 1) {
        return 4;
    }

    auto context_params = llama_context_default_params();
    context_params.n_ctx = context_size;
    context_params.n_batch = 512;
    context_params.n_ubatch = 512;
    context_params.n_threads = 4;
    context_params.n_threads_batch = 4;
    context_params.no_perf = true;
    std::unique_ptr<llama_context, decltype(&llama_free)> context(
        llama_init_from_model(model.get(), context_params), llama_free);
    if (!context) {
        return 3;
    }
    for (int offset = 0; offset < count; offset += 512) {
        int batch = std::min(512, count - offset);
        if (llama_decode(context.get(), llama_batch_get_one(tokens.data() + offset, batch)) != 0) {
            return 4;
        }
    }

    std::unique_ptr<llama_sampler, decltype(&llama_sampler_free)> sampler(
        llama_sampler_init_greedy(), llama_sampler_free);
    if (!sampler) {
        return 3;
    }
    std::string result;
    int limit = std::min(max_generated, context_size - count);
    for (int i = 0; i < limit; ++i) {
        llama_token token = llama_sampler_sample(sampler.get(), context.get(), -1);
        if (llama_vocab_is_eog(vocab, token)) {
            std::cout.write(result.data(), (std::streamsize) result.size());
            return std::cout.good() ? 0 : 5;
        }
        if (llama_vocab_is_control(vocab, token)) {
            return 4;
        }
        char piece[4096];
        int bytes = llama_token_to_piece(vocab, token, piece, sizeof(piece), 0, true);
        if (bytes < 0 || result.size() + (size_t) bytes > 8192) {
            return 4;
        }
        result.append(piece, (size_t) bytes);
        if (llama_decode(context.get(), llama_batch_get_one(&token, 1)) != 0) {
            return 4;
        }
    }
    // Never return a truncated result as successful.
    return 4;
}

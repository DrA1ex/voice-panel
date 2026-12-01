#include "PacedStreamingProbe.h"
#include "sherpa-onnx/c-api/c-api.h"

#include <chrono>
#include <cstdint>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <memory>
#include <sys/resource.h>
#include <thread>

using Clock = std::chrono::steady_clock;
using namespace vp_research;

static double now() {
    return std::chrono::duration<double>(Clock::now().time_since_epoch()).count();
}

static std::vector<float> readPCM(const char *path) {
    std::ifstream input(path, std::ios::binary | std::ios::ate);
    const auto size = input.tellg();
    if (size <= 0 || size > 120 * 16000 * 2 || size % 2 != 0) {
        throw std::runtime_error("expected nonempty PCM16LE, maximum 120 seconds");
    }
    input.seekg(0);
    std::vector<unsigned char> bytes(static_cast<std::size_t>(size));
    if (!input.read(reinterpret_cast<char *>(bytes.data()), size)) {
        throw std::runtime_error("could not read complete PCM file");
    }
    std::vector<float> pcm(bytes.size() / 2);
    for (std::size_t i = 0; i < pcm.size(); ++i) {
        const int value = int(bytes[i * 2]) + (int(bytes[i * 2 + 1]) << 8);
        pcm[i] = float(value >= 32768 ? value - 65536 : value) / 32768;
    }
    return pcm;
}

static void writeJSONString(const std::string &text) {
    constexpr char hex[] = "0123456789abcdef";
    std::cout << '"';
    for (unsigned char c : text) {
        if (c == '"' || c == '\\') std::cout << '\\' << char(c);
        else if (c < 32) std::cout << "\\u00" << hex[c >> 4] << hex[c & 15];
        else std::cout << char(c);
    }
    std::cout << '"';
}

static long long peakRSSBytes() {
    rusage usage{};
    if (getrusage(RUSAGE_SELF, &usage) != 0) throw std::runtime_error("getrusage failed");
#ifdef __APPLE__
    return usage.ru_maxrss;
#else
    return static_cast<long long>(usage.ru_maxrss) * 1024;
#endif
}

// The separate, non-streaming export of the same model family is a diagnostic
// control, not the existing VoicePanel dual draft/final pipeline.
static void runOffline(const std::vector<float> &pcm, int threads, const std::string &encoder,
                       const std::string &decoder, const std::string &joiner, const std::string &tokens) {
    SherpaOnnxOfflineRecognizerConfig config{};
    config.feat_config.sample_rate = 16000;
    config.feat_config.feature_dim = 128;
    config.model_config.transducer.encoder = encoder.c_str();
    config.model_config.transducer.decoder = decoder.c_str();
    config.model_config.transducer.joiner = joiner.c_str();
    config.model_config.tokens = tokens.c_str();
    config.model_config.num_threads = threads;
    config.model_config.provider = "cpu";
    config.model_config.model_type = "nemo_transducer";
    config.decoding_method = "greedy_search";
    config.max_active_paths = 4;
    const double loadStart = now();
    std::unique_ptr<const SherpaOnnxOfflineRecognizer, decltype(&SherpaOnnxDestroyOfflineRecognizer)>
        recognizer(SherpaOnnxCreateOfflineRecognizer(&config), SherpaOnnxDestroyOfflineRecognizer);
    if (!recognizer) throw std::runtime_error("offline recognizer creation failed");
    std::unique_ptr<const SherpaOnnxOfflineStream, decltype(&SherpaOnnxDestroyOfflineStream)>
        stream(SherpaOnnxCreateOfflineStream(recognizer.get()), SherpaOnnxDestroyOfflineStream);
    if (!stream) throw std::runtime_error("offline stream creation failed");
    const double loadSeconds = now() - loadStart;
    const double released = now();
    SherpaOnnxAcceptWaveformOffline(stream.get(), 16000, pcm.data(), int32_t(pcm.size()));
    SherpaOnnxDecodeOfflineStream(recognizer.get(), stream.get());
    std::unique_ptr<const SherpaOnnxOfflineRecognizerResult,
        decltype(&SherpaOnnxDestroyOfflineRecognizerResult)>
        result(SherpaOnnxGetOfflineStreamResult(stream.get()), SherpaOnnxDestroyOfflineRecognizerResult);
    if (!result || !result->text) throw std::runtime_error("missing offline result");
    const std::string text(result->text);
    const double finalizationSeconds = now() - released;
    std::cout << std::setprecision(9)
        << "{\"schema\":1,\"mode\":\"offline\",\"runtimeVersion\":\"1.13.2\","
        << "\"candidate\":\"parakeet-unified-en-int8\",\"language\":\"en\",\"provider\":\"cpu\",\"threads\":" << threads
        << ",\"sampleRate\":16000,\"loadSeconds\":" << loadSeconds
        << ",\"acceptedSamples\":" << pcm.size() << ",\"finalizationSeconds\":" << finalizationSeconds
        << ",\"peakRSSBytes\":" << peakRSSBytes() << ",\"finalText\":";
    writeJSONString(text);
    std::cout << "}\n";
}

int main(int argc, char **argv) {
    try {
        if (argc != 4 && !(argc == 5 && std::string(argv[4]) == "--offline")) {
            throw std::invalid_argument("usage: probe PARAKEET_MODEL_DIR INPUT_PCM16LE THREADS [--offline]");
        }
        const char *version = SherpaOnnxGetVersionStr();
        if (!version || std::string(version) != "1.13.2") {
            throw std::runtime_error("this experiment requires sherpa-onnx 1.13.2");
        }
        std::size_t parsed = 0;
        const int threads = std::stoi(argv[3], &parsed);
        if (parsed != std::string(argv[3]).size() || threads < 1 || threads > 16) {
            throw std::invalid_argument("threads must be 1–16");
        }
        const std::filesystem::path dir(argv[1]);
        const auto encoder = (dir / "encoder.int8.onnx").string();
        const auto decoder = (dir / "decoder.int8.onnx").string();
        const auto joiner = (dir / "joiner.int8.onnx").string();
        const auto tokens = (dir / "tokens.txt").string();
        for (const auto &path : {encoder, decoder, joiner, tokens}) {
            if (!std::filesystem::is_regular_file(path)) {
                throw std::runtime_error("missing package file: " + path);
            }
        }
        const auto pcm = readPCM(argv[2]);
        if (argc == 5) {
            runOffline(pcm, threads, encoder, decoder, joiner, tokens);
            return 0;
        }
        SherpaOnnxOnlineRecognizerConfig config{};
        config.feat_config.sample_rate = 16000;
        config.feat_config.feature_dim = 128;
        config.model_config.transducer.encoder = encoder.c_str();
        config.model_config.transducer.decoder = decoder.c_str();
        config.model_config.transducer.joiner = joiner.c_str();
        config.model_config.tokens = tokens.c_str();
        config.model_config.num_threads = threads;
        config.model_config.provider = "cpu";
        config.decoding_method = "greedy_search";
        config.enable_endpoint = 0;

        const double loadStart = now();
        std::unique_ptr<const SherpaOnnxOnlineRecognizer, decltype(&SherpaOnnxDestroyOnlineRecognizer)>
            recognizer(SherpaOnnxCreateOnlineRecognizer(&config), SherpaOnnxDestroyOnlineRecognizer);
        if (!recognizer) throw std::runtime_error("recognizer creation failed");
        std::unique_ptr<const SherpaOnnxOnlineStream, decltype(&SherpaOnnxDestroyOnlineStream)>
            stream(SherpaOnnxCreateOnlineStream(recognizer.get()), SherpaOnnxDestroyOnlineStream);
        if (!stream) throw std::runtime_error("stream creation failed");
        const double loadSeconds = now() - loadStart;
        StreamOperations ops{
            now,
            [](double deadline) {
                std::this_thread::sleep_until(Clock::time_point(
                    std::chrono::duration_cast<Clock::duration>(std::chrono::duration<double>(deadline))));
            },
            [&](const float *samples, std::size_t count) {
                SherpaOnnxOnlineStreamAcceptWaveform(stream.get(), 16000, samples, int32_t(count));
            },
            [&] { return SherpaOnnxIsOnlineStreamReady(recognizer.get(), stream.get()) != 0; },
            [&] { SherpaOnnxDecodeOnlineStream(recognizer.get(), stream.get()); },
            [&] {
                std::unique_ptr<const SherpaOnnxOnlineRecognizerResult,
                    decltype(&SherpaOnnxDestroyOnlineRecognizerResult)>
                    result(SherpaOnnxGetOnlineStreamResult(recognizer.get(), stream.get()),
                        SherpaOnnxDestroyOnlineRecognizerResult);
                if (!result || !result->text) throw std::runtime_error("missing native result");
                return std::string(result->text);
            },
            [&] { SherpaOnnxOnlineStreamInputFinished(stream.get()); }
        };
        const auto result = runPaced(pcm, ops);
        const long long peakBytes = peakRSSBytes();
        std::cout << std::setprecision(9)
            << "{\"schema\":1,\"mode\":\"streaming\",\"runtimeVersion\":\"1.13.2\",\"candidate\":\"parakeet-unified-en-int8\","
            << "\"language\":\"en\",\"provider\":\"cpu\",\"threads\":" << threads
            << ",\"sampleRate\":16000,\"loadSeconds\":" << loadSeconds
            << ",\"acceptedSamples\":" << result.acceptedSamples
            << ",\"decodeCalls\":" << result.decodeCalls
            << ",\"partialChanges\":" << result.partialChanges
            << ",\"firstPartialSeconds\":";
        if (result.firstPartialSeconds < 0) std::cout << "null";
        else std::cout << result.firstPartialSeconds;
        std::cout << ",\"finalizationSeconds\":" << result.finalizationSeconds
            << ",\"maximumFeedLagSeconds\":" << result.maximumFeedLagSeconds
            << ",\"peakRSSBytes\":" << peakBytes << ",\"finalText\":";
        writeJSONString(result.finalText);
        std::cout << "}\n";
        return 0;
    } catch (const std::exception &error) {
        std::cerr << "streaming probe failed: " << error.what() << '\n';
        return 1;
    }
}

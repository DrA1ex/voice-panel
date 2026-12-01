#include "sherpa-onnx/c-api/c-api.h"

#include <chrono>
#include <filesystem>
#include <iomanip>
#include <iostream>
#include <memory>
#include <stdexcept>
#include <string>
#include <sys/resource.h>
#include <vector>

using Clock = std::chrono::steady_clock;

static double secondsSince(Clock::time_point start) {
    return std::chrono::duration<double>(Clock::now() - start).count();
}

static int boundedInt(const char *arg, int max) {
    std::size_t parsed = 0;
    int value = std::stoi(arg, &parsed);
    if (parsed != std::string(arg).size() || value < 1 || value > max) {
        throw std::invalid_argument("integer argument outside permitted range");
    }
    return value;
}

static std::vector<float> readPCM() {
    constexpr std::size_t limit = 30 * 16000 * 2;
    std::vector<unsigned char> bytes(limit + 2);
    std::cin.read(reinterpret_cast<char *>(bytes.data()), bytes.size());
    auto count = static_cast<std::size_t>(std::cin.gcount());
    if (!std::cin.eof() || std::cin.bad() || count == 0 || count > limit || count % 2) {
        throw std::runtime_error("expected nonempty PCM16LE stdin, up to 30 seconds");
    }
    std::vector<float> pcm(count / 2);
    for (std::size_t i = 0; i < pcm.size(); ++i) {
        int value = int(bytes[i * 2]) + (int(bytes[i * 2 + 1]) << 8);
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

static long long peakRSS() {
    rusage usage{};
    if (getrusage(RUSAGE_SELF, &usage) != 0) throw std::runtime_error("getrusage failed");
#ifdef __APPLE__
    return usage.ru_maxrss;
#else
    return static_cast<long long>(usage.ru_maxrss) * 1024;
#endif
}

int main(int argc, char **argv) {
    try {
        if (argc != 5) throw std::invalid_argument("usage: probe MODEL_DIR THREADS PAIRS HOTWORDS_CSV < sample.pcm");
        const char *version = SherpaOnnxGetVersionStr();
        if (!version || std::string(version) != "1.13.2") {
            throw std::runtime_error("requires sherpa-onnx 1.13.2");
        }
        int threads = boundedInt(argv[2], 16);
        int pairs = boundedInt(argv[3], 5);
        std::string hotwords = argv[4];
        if (hotwords.empty() || hotwords.size() > 256 || hotwords.find_first_of("\r\n\t") != std::string::npos) {
            throw std::invalid_argument("expected bounded, nonempty hotwords CSV");
        }
        const auto pcm = readPCM();
        const std::filesystem::path dir(argv[1]);
        const auto conv = (dir / "conv_frontend.onnx").string();
        const auto encoder = (dir / "encoder.int8.onnx").string();
        const auto decoder = (dir / "decoder.int8.onnx").string();
        const auto tokenizer = (dir / "tokenizer").string();
        SherpaOnnxOfflineRecognizerConfig config{};
        config.feat_config.sample_rate = 16000;
        config.feat_config.feature_dim = 80;
        config.model_config.provider = "cpu";
        config.model_config.num_threads = threads;
        auto &qwen = config.model_config.qwen3_asr;
        qwen.conv_frontend = conv.c_str();
        qwen.encoder = encoder.c_str();
        qwen.decoder = decoder.c_str();
        qwen.tokenizer = tokenizer.c_str();
        qwen.max_total_len = 512;
        qwen.max_new_tokens = 512;
        qwen.temperature = 0.000001f;
        qwen.top_p = 0.8f;
        qwen.seed = 42;
        qwen.hotwords = "";
        config.decoding_method = "greedy_search";
        config.max_active_paths = 4;
        config.hotwords_score = 1.5f;

        auto start = Clock::now();
        std::unique_ptr<const SherpaOnnxOfflineRecognizer, decltype(&SherpaOnnxDestroyOfflineRecognizer)>
            recognizer(SherpaOnnxCreateOfflineRecognizer(&config), SherpaOnnxDestroyOfflineRecognizer);
        if (!recognizer) throw std::runtime_error("recognizer creation failed");
        std::cout << std::setprecision(9) << "{\"type\":\"header\",\"runtime\":\"1.13.2\",\"samples\":"
                  << pcm.size() << ",\"load_seconds\":" << secondsSince(start) << "}" << std::endl;

        auto trial = [&](int pair, bool biased) {
            auto begin = Clock::now();
            std::unique_ptr<const SherpaOnnxOfflineStream, decltype(&SherpaOnnxDestroyOfflineStream)>
                stream(SherpaOnnxCreateOfflineStream(recognizer.get()), SherpaOnnxDestroyOfflineStream);
            if (!stream) throw std::runtime_error("stream creation failed");
            const char *value = biased ? hotwords.c_str() : "";
            SherpaOnnxOfflineStreamSetOption(stream.get(), "hotwords", value);
            const char *actual = SherpaOnnxOfflineStreamGetOption(stream.get(), "hotwords");
            if (!actual || std::string(actual) != value) throw std::runtime_error("stream option mismatch");
            SherpaOnnxAcceptWaveformOffline(stream.get(), 16000, pcm.data(), int32_t(pcm.size()));
            SherpaOnnxDecodeOfflineStream(recognizer.get(), stream.get());
            std::unique_ptr<const SherpaOnnxOfflineRecognizerResult, decltype(&SherpaOnnxDestroyOfflineRecognizerResult)>
                result(SherpaOnnxGetOfflineStreamResult(stream.get()), SherpaOnnxDestroyOfflineRecognizerResult);
            if (!result || !result->text) throw std::runtime_error("missing native result");
            const double seconds = secondsSince(begin);
            std::cout << "{\"type\":\"trial\",\"pair\":" << pair << ",\"mode\":\"" << (biased ? "on" : "off")
                      << "\",\"seconds\":" << seconds << ",\"peak_rss_bytes\":" << peakRSS() << ",\"text\":";
            writeJSONString(result->text);
            std::cout << "}" << std::endl;
        };
        trial(-1, false);
        trial(-1, true);
        for (int pair = 0; pair < pairs; ++pair) {
            trial(pair, pair % 2 != 0);
            trial(pair, pair % 2 == 0);
        }
        return 0;
    } catch (const std::exception &error) {
        std::cerr << "Qwen hotwords probe failed: " << error.what() << '\n';
        return 1;
    }
}

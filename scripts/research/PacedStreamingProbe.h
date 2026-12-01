#pragma once

#include <algorithm>
#include <cstddef>
#include <functional>
#include <stdexcept>
#include <string>
#include <vector>

namespace vp_research {
struct StreamOperations {
    std::function<double()> now;
    std::function<void(double)> sleepUntil;
    std::function<void(const float *, std::size_t)> accept;
    std::function<bool()> ready;
    std::function<void()> decode;
    std::function<std::string()> text;
    std::function<void()> finish;
};

struct StreamReport {
    std::size_t acceptedSamples = 0;
    std::size_t decodeCalls = 0;
    std::size_t partialChanges = 0;
    double firstPartialSeconds = -1;
    double finalizationSeconds = 0;
    double maximumFeedLagSeconds = 0;
    std::string finalText;
};

// A serial, paced file experiment, not a microphone queue or production engine.
// A process-level watchdog is required for native calls that never return.
inline StreamReport runPaced(const std::vector<float> &pcm, StreamOperations &ops) {
    constexpr std::size_t rate = 16000;
    constexpr std::size_t chunk = 1600;
    constexpr double maxLag = 2;
    constexpr double finalLimit = 15;
    if (pcm.empty() || pcm.size() > 120 * rate) {
        throw std::invalid_argument("expected 0–120 seconds of mono PCM");
    }
    StreamReport report;
    const double start = ops.now();
    const double release = start + double(pcm.size()) / rate;
    auto drain = [&](double deadline) {
        while (ops.ready()) {
            if (ops.now() >= deadline || report.decodeCalls >= 100000) {
                throw std::runtime_error("decode deadline or step budget exceeded");
            }
            ops.decode();
            ++report.decodeCalls;
        }
        if (ops.now() >= deadline) {
            throw std::runtime_error("decode deadline exceeded");
        }
    };
    std::string previous;
    while (report.acceptedSamples < pcm.size()) {
        const std::size_t count = std::min(chunk, pcm.size() - report.acceptedSamples);
        const double due = start + double(report.acceptedSamples + count) / rate;
        ops.sleepUntil(due);
        const double lag = std::max(0.0, ops.now() - due);
        report.maximumFeedLagSeconds = std::max(report.maximumFeedLagSeconds, lag);
        if (lag >= maxLag) {
            throw std::runtime_error("realtime feed lag exceeded");
        }
        ops.accept(pcm.data() + report.acceptedSamples, count);
        report.acceptedSamples += count;
        drain(due + maxLag);
        const std::string current = ops.text();
        if (current != previous) {
            ++report.partialChanges;
            if (!current.empty() && report.firstPartialSeconds < 0) {
                report.firstPartialSeconds = ops.now() - start;
            }
            previous = current;
        }
    }
    // The pinned Parakeet implementation flushes the short final center chunk
    // and pads right context after InputFinished. Never discard the real tail.
    ops.finish();
    drain(release + finalLimit);
    report.finalText = ops.text();
    report.finalizationSeconds = ops.now() - release;
    if (report.finalizationSeconds >= finalLimit) {
        throw std::runtime_error("finalization deadline exceeded");
    }
    return report;
}
} // namespace vp_research

#include "PacedStreamingProbe.h"

#include <cassert>
#include <iostream>

using namespace vp_research;

struct FakeStream {
    double clock = 0;
    std::vector<float> received;
    std::size_t pending = 0;
    bool finished = false;
    bool stuck = false;
    double decodeDelay = 0.01;
    std::string current;

    StreamOperations operations() {
        return {
            [&] { return clock; },
            [&](double due) { clock = std::max(clock, due); },
            [&](const float *samples, std::size_t count) {
                assert(!finished);
                received.insert(received.end(), samples, samples + count);
                ++pending;
            },
            [&] { return stuck || pending > 0; },
            [&] {
                clock += decodeDelay;
                if (pending) --pending;
                current = finished ? "final tail" : "partial";
            },
            [&] { return current; },
            [&] { assert(!finished); finished = true; ++pending; }
        };
    }
};

int main() {
    std::vector<float> pcm(3207);
    for (std::size_t i = 0; i < pcm.size(); ++i) pcm[i] = float(i) / pcm.size();
    FakeStream normal;
    auto ops = normal.operations();
    auto result = runPaced(pcm, ops);
    assert(normal.received == pcm && normal.finished);
    assert(result.acceptedSamples == pcm.size());
    assert(result.decodeCalls == 4 && result.partialChanges == 1);
    assert(result.firstPartialSeconds >= 0.1 && result.finalText == "final tail");
    assert(result.finalizationSeconds > 0 && result.finalizationSeconds < 0.1);

    FakeStream empty;
    ops = empty.operations();
    ops.text = [] { return std::string(); };
    result = runPaced(pcm, ops);
    assert(result.finalText.empty() && result.firstPartialSeconds == -1);

    for (bool stuck : {false, true}) {
        FakeStream failed;
        failed.stuck = stuck;
        failed.decodeDelay = 3;
        ops = failed.operations();
        bool rejected = false;
        try { runPaced(pcm, ops); } catch (const std::runtime_error &) { rejected = true; }
        assert(rejected && !failed.finished);
    }
    FakeStream finalTimeout;
    ops = finalTimeout.operations();
    ops.finish = [&] { finalTimeout.finished = true; finalTimeout.clock += 16; };
    bool rejected = false;
    try { runPaced(pcm, ops); } catch (const std::runtime_error &) { rejected = true; }
    assert(rejected && finalTimeout.finished);
    rejected = false;
    try { runPaced({}, ops); } catch (const std::invalid_argument &) { rejected = true; }
    assert(rejected);
    std::cout << "Paced streaming checks passed (tail, partial, empty, slow, stuck, finalization, invalid input).\n";
}

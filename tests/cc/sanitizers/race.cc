// Two threads take turns writing counter, the turns ordered only by relaxed
// atomics, which order nothing for TSan. Not every unordered pair is reported,
// so there are ten of them.
#include <atomic>
#include <chrono>
#include <cstdio>
#include <thread>

static int counter;
static std::atomic<int> turn;

static void write_on_turns(int first) {
    for (int t = first; t < 10; t += 2) {
        while (turn.load(std::memory_order_relaxed) != t) std::this_thread::sleep_for(std::chrono::milliseconds(1));
        ++counter;
        turn.store(t + 1, std::memory_order_relaxed);
    }
}

int main() {
    std::thread writer(write_on_turns, 0);
    write_on_turns(1);
    writer.join();
    std::puts("flazel race unchecked");
    return 0;
}

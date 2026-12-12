#include <windows.h>
#include <cassert>
#include <chrono>
#include <filesystem>
#include <fstream>
#include <future>
#include <iostream>
#include <optional>
#include <thread>
#include "BenchmarkEngine.h"

using namespace std::chrono_literals;

int wmain(int argc, wchar_t** argv)
{
    if (argc > 3)
    {
        // The benchmark launches this test executable with DiskSpd arguments.
        return 0;
    }
    assert(argc == 3);
    std::filesystem::path root = argv[2];
    std::filesystem::create_directory(root);
    auto invalidExe = root / L"invalid.exe";
    std::ofstream(invalidExe) << "Invalid Windows executable";
    DWORD binaryType = 0;
    if (GetBinaryTypeW(invalidExe.c_str(), &binaryType))
    {
        std::cout << "Windows reported binary type " << binaryType << " for the invalid executable" << std::endl;
    }

    cdm::BenchmarkEngine engine;
    cdm::BenchConfig config;
    config.rootPath = root.wstring() + L"\\";
    config.diskSpdPath = argv[1];
    config.testCount = 1;
    config.testSizeMiB = 16;
    config.benchSize[0] = 1024;
    config.benchQueues[0] = 1;
    config.benchThreads[0] = 1;
    config.slots = { 0 };
    config.measureTime = 1;
    config.intervalTime = 0;

    auto run = [&](cdm::BenchConfig const& settings, bool stop)
    {
        struct Result
        {
            int updates = 0;
            cdm::BenchResults scores{};
            std::optional<cdm::BenchError> error;
        } result;

        std::promise<void> running;
        std::promise<void> finished;
        auto runningFuture = running.get_future();
        auto finishedFuture = finished.get_future();
        cdm::BenchCallbacks callbacks;
        callbacks.status = [&](auto const& status)
        {
            if (stop && (settings.intervalTime ? status.starts_with(L"Interval Time") : status == L"Preparing... Sequential Read"))
            {
                running.set_value();
            }
        };
        callbacks.error = [&](auto error) { result.error = error; };
        callbacks.score = [&](auto const& scores) { ++result.updates; result.scores = scores; };
        callbacks.finished = [&] { finished.set_value(); };
        assert(engine.Start(settings, {}, callbacks));
        if (stop)
        {
            assert(runningFuture.wait_for(10s) == std::future_status::ready);
            std::this_thread::sleep_for(settings.intervalTime ? 50ms : 1000ms);
            auto start = std::chrono::steady_clock::now();
            engine.Stop();
            if (settings.intervalTime)
            {
                assert(finishedFuture.wait_for(750ms) == std::future_status::ready);
                std::cout << "Interval stop to cleanup (ms): " << std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - start).count() << std::endl;
            }
        }
        assert(finishedFuture.wait_for(20s) == std::future_status::ready);

        for (auto const& entry : std::filesystem::directory_iterator(root))
        {
            assert(entry.path() == invalidExe);
        }
        return result;
    };

    auto badConfig = config;
    badConfig.diskSpdPath = invalidExe.wstring();
    assert(run(badConfig, false).error == cdm::BenchError::DiskSpdFailed);
    std::cout << "Invalid executable reported a DiskSpd error and cleaned up\n";
    badConfig.diskSpdPath = std::filesystem::absolute(argv[0]).wstring();
    assert(run(badConfig, false).error == cdm::BenchError::DiskSpdFailed);
    std::cout << "A child exiting without a score reported an error and cleaned up\n";
    auto result = run(config, false);
    assert(!result.error);
    assert(result.updates == 2);
    std::cout << "Score notifications: " << result.updates << std::endl;
    assert(result.scores.readScore[0] > 0 && result.scores.writeScore[0] > 0);
    assert(result.scores.readLatency[0] > 0 && result.scores.writeLatency[0] > 0);
    std::cout << "Upstream DiskSpd returned positive read and write throughput and latency\n";
    config.intervalTime = 10;
    assert(!run(config, true).error);
    config.intervalTime = 0;
    config.measureTime = 9;
    assert(!run(config, true).error);
    std::cout << "Stopped a new run promptly and cleaned up\n";
}

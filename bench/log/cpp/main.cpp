#include <cstdio>
#include <string>
#include <thread>
#include <vector>

#include <quill/Backend.h>
#include <quill/Frontend.h>
#include <quill/LogMacros.h>
#include <quill/Logger.h>
#include <quill/sinks/ConsoleSink.h>
#include <spdlog/sinks/stdout_sinks.h>
#include <spdlog/spdlog.h>

using namespace std::string_view_literals;

template<class Emit>
void run(std::string_view row, int n, Emit emit) {
    auto work = [&](int start, int end) {
        for (int id = start; id < end; ++id)
            emit("/items"sv, id, id + 0.25);
    };
    if (row == "many") {
        std::vector<std::jthread> threads;
        for (int i = 0; i < 8; ++i)
            threads.emplace_back(work, i * n / 8, (i + 1) * n / 8);
    } else {
        work(0, n);
    }
}

// These are format-string loggers. The only string argument is known JSON-safe.
#define JSON_BODY R"("message":"served","path":"{}","id":{},"ms":{}}})"
#define TEXT_BODY "served path={} id={} ms={}"

int main(int, char** argv) {
    std::string_view lane = argv[1], row = argv[2];
    int n = std::stoi(argv[3]);
    bool async = lane == "async";
    std::setvbuf(stderr, nullptr, async ? _IOFBF : _IONBF, BUFSIZ);
    std::string shared = row == "shared" ? R"("service":"api","shard":7,)" : "";
    if (lane == "spdlog") {
        auto log = spdlog::stderr_logger_mt("bench");
        log->set_pattern(row == "text" ? "%Y-%m-%dT%H:%M:%S.%eZ %l %v" :
            R"({"time":"%Y-%m-%dT%H:%M:%S.%eZ","level":"%l",)" + shared + "%v",
            spdlog::pattern_time_type::utc);
        run(row, n, [&](auto path, int id, double ms) {
            if (row == "skip") log->debug(JSON_BODY, path, id, ms);
            else if (row == "text") log->info(TEXT_BODY, path, id, ms);
            else log->info(JSON_BODY, path, id, ms);
        });
    } else {
        quill::Backend::start();
        quill::ConsoleSinkConfig config;
        config.set_stream("stderr");
        auto sink = quill::Frontend::create_or_get_sink<quill::ConsoleSink>("bench", config);
        std::string pattern = row == "text" ? "%(time) %(log_level) %(message)" :
            R"fmt({"time":"%(time)","level":"%(log_level)",)fmt" + shared + "%(message)";
        auto log = quill::Frontend::create_or_get_logger("bench", sink,
            quill::PatternFormatterOptions{pattern, "%Y-%m-%dT%H:%M:%S.%QmsZ", quill::Timezone::GmtTime},
            quill::ClockSource::system());
        log->set_log_level(quill::LogLevel::Info);
        if (!async) log->set_immediate_flush();
        run(row, n, [&](auto path, int id, double ms) {
            if (row == "skip") LOG_DEBUG(log, JSON_BODY, path, id, ms);
            else if (row == "text") LOG_INFO(log, TEXT_BODY, path, id, ms);
            else LOG_INFO(log, JSON_BODY, path, id, ms);
        });
        quill::Backend::stop();
    }
}

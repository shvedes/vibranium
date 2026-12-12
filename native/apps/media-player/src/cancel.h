#pragma once

#include <atomic>
#include <memory>

// One job's cooperative cancellation flag. The dispatcher owns the token;
// lane threads poll it between steps and SupervisedChild polls it while
// waiting on a worker, where firing it kills and reaps the child.
class CancelToken {
public:
    CancelToken() : _flag(std::make_shared<std::atomic_bool>(false)) {}
    void cancel() const { _flag->store(true, std::memory_order_relaxed); }
    bool cancelled() const { return _flag->load(std::memory_order_relaxed); }

private:
    std::shared_ptr<std::atomic_bool> _flag;
};

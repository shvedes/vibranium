#pragma once

#include <QString>

#include <expected>
#include <utility>

namespace vb {

// Typed backend error shared by Result<T> and the typed boundary variants.
struct BackendError {
    QString code;
    QString message;
};

// C++23 expected value-or-error result for in-process typed requests. The
// accessor names are stable for existing call sites.
template <typename T>
using Expected = std::expected<T, BackendError>;

template <typename T>
class Result {
public:
    Result(T value) : _expected(std::move(value)) {}

    static Result fail(const QString &code, const QString &message)
    {
        return Result(BackendError{code, message});
    }

    bool ok() const { return _expected.has_value(); }
    const T &value() const { return *_expected; }
    T take() { return std::move(*_expected); }
    const QString &errorCode() const { return _expected.error().code; }
    const QString &errorMessage() const { return _expected.error().message; }

private:
    explicit Result(BackendError error) : _expected(std::unexpect, std::move(error)) {}

    Expected<T> _expected;
};

} // namespace vb

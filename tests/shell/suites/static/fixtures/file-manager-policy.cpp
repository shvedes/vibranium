// Protocol-free checks for the File Manager's notification eligibility. The
// policy reads a real clock, so the quiet windows are exercised with short
// sleeps rather than a fake time source.

#include "notificationpolicy.h"

#include <QCoreApplication>
#include <QEventLoop>

#include <cstdio>

namespace {

int failures = 0;

void check(bool condition, const char *name)
{
    std::printf("%s %s\n", condition ? "ok" : "fail", name);
    if (!condition)
        ++failures;
}

NotificationPolicy::Snapshot snapshot(qint64 done, qint64 total,
                                      qint64 bytesDone, qint64 bytesTotal,
                                      qint64 filesDone = 0, qint64 filesTotal = 0,
                                      bool preparing = false)
{
    NotificationPolicy::Snapshot work;
    work.done = done;
    work.total = total;
    work.bytesDone = bytesDone;
    work.bytesTotal = bytesTotal;
    work.filesDone = filesDone;
    work.filesTotal = filesTotal;
    work.preparing = preparing;
    return work;
}

void waitMs(int ms)
{
    QElapsedTimer timer;
    timer.start();
    while (timer.elapsed() < ms)
        QCoreApplication::processEvents(QEventLoop::AllEvents, 5);
}

} // namespace

int main(int argc, char **argv)
{
    QCoreApplication app(argc, argv);

    {
        NotificationPolicy policy;
        check(!policy.eligible(), "a new operation starts silent");
        check(!policy.observe(snapshot(0, 1, 0, 1024 * 1024)),
              "a fresh small copy stays silent");
    }

    {
        NotificationPolicy policy;
        waitMs(470);
        check(!policy.observe(snapshot(1024 * 1024, 1024 * 1024,
                                       1024 * 1024, 1024 * 1024)),
              "a completed same-filesystem move stays silent");
        check(!policy.settle(), "and its terminal summary stays silent");
    }

    {
        NotificationPolicy policy;
        waitMs(470);
        check(policy.observe(snapshot(1024 * 1024, 10 * 1024 * 1024,
                                      1024 * 1024, 10 * 1024 * 1024)),
              "a substantial remaining byte count promotes");
        check(policy.observe(snapshot(0, 1, 0, 0)),
              "and the decision latches through later progress");
    }

    {
        NotificationPolicy policy;
        waitMs(470);
        check(!policy.observe(snapshot(99, 100, 99 * 1024 * 1024,
                                       100 * 1024 * 1024)),
              "an operation about to finish does not open a card");
        check(!policy.settle(), "and still settles silently");
    }

    {
        NotificationPolicy policy;
        waitMs(470);
        check(policy.observe(snapshot(1, 1000, 0, 0, 1, 1000)),
              "many remaining entries promote");
    }

    {
        NotificationPolicy policy;
        waitMs(470);
        check(!policy.observe(snapshot(5, 10, 0, 0, 5, 10)),
              "a small entry set stays silent");
    }

    {
        NotificationPolicy policy;
        waitMs(470);
        check(!policy.observe(snapshot(0, 0, 0, 0, 0, 0, true)),
              "preparation is quiet at first");
        waitMs(260);
        check(policy.observe(snapshot(0, 0, 0, 0, 0, 0, true)),
              "a long preparation promotes");
    }

    {
        NotificationPolicy policy;
        waitMs(1230);
        check(policy.observe(snapshot(1, 1, 0, 0)),
              "unknown progress promotes on elapsed time");
    }

    {
        NotificationPolicy policy;
        waitMs(1230);
        check(policy.settle(), "an unobserved long run still settles visibly");
    }

    {
        NotificationPolicy policy;
        waitMs(470);
        check(!policy.observe(snapshot(1, 2, 1000, 2000)),
              "a small first read is not substantial");
        check(!policy.settle(), "and does not promote at the end");
    }

    std::printf("%d failure(s)\n", failures);
    return failures == 0 ? 0 : 1;
}

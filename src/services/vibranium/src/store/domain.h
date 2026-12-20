#pragma once

// The extension point. A domain owns one slice of durable state and
// everything the daemon does with it:
//
//   name()            "<name>.pub.json" publication, Snapshot key,
//                     Committed domain name and Faults key
//   dbusProperty()    the org.vibranium.Daemon1 property carrying
//                     propertyBody() (nullptr: Snapshot only)
//   seed()            startup seed from the last valid publication;
//                     no scans, no catalog, no file walks
//   body()            the publication body (stamped revision/epoch)
//   registerVerbs()   group/verb handlers behind every transport
//   registerTransacts()
//                     D-Bus Transact(expectedRevision, domain, json)
//   watches()/adopt() resident external-edit adoption
//
// Adding a domain: implement this interface under src/domains/<name>/,
// construct it in Store::Store (registration order is publication and
// property order), and register its CLI words in
// src/cli/commands.cpp. Nothing else in the core changes.

#include "core/json.h"
#include "store/reply.h"

#include <functional>
#include <map>
#include <string>
#include <vector>

namespace vb {

class Store;

using VerbHandler = std::function<Reply(const json::Value &body)>;
using TransactHandler = std::function<Reply(uint64_t expectedRevision, const json::Value &ops)>;

// group -> verb -> handler. Every transport (socket, one-shot writer,
// D-Bus) funnels through Store::dispatchLocked and this table.
class VerbTable {
public:
    void add(const std::string &group, const std::string &verb, VerbHandler handler)
    {
        groups_[group][verb] = std::move(handler);
    }
    bool hasGroup(const std::string &group) const { return groups_.contains(group); }
    const VerbHandler *find(const std::string &group, const std::string &verb) const
    {
        const auto g = groups_.find(group);
        if (g == groups_.end())
            return nullptr;
        const auto v = g->second.find(verb);
        return v == g->second.end() ? nullptr : &v->second;
    }

private:
    std::map<std::string, std::map<std::string, VerbHandler>> groups_;
};

// D-Bus Transact domain string -> handler (several strings may map to
// one domain, e.g. "hypr" and "hypr.observe").
using TransactTable = std::map<std::string, TransactHandler>;

// One inotify interest: a directory and the entry names in it that
// matter (empty = any entry). Debounced interests coalesce bursts.
struct WatchSpec {
    std::string dir;
    std::vector<std::string> names;
    int debounceMs = 0;
};

struct AdoptOutcome {
    std::vector<std::string> committedDomains;
    bool propertiesChanged = false;
};

class Domain {
public:
    explicit Domain(Store &store)
        : store_(store)
    {
    }
    Domain(const Domain &) = delete;
    Domain &operator=(const Domain &) = delete;
    virtual ~Domain() = default;

    virtual const char *name() const = 0;
    virtual const char *dbusProperty() const { return nullptr; }
    virtual void seed() {}
    // Fresh-load before a D-Bus Snapshot() builds the bodies.
    virtual void refresh() {}
    virtual json::Value body() = 0;
    virtual json::Value propertyBody() { return body(); }
    virtual const std::string &fault() const = 0;
    virtual void registerVerbs(VerbTable &table) = 0;
    virtual void registerTransacts(TransactTable &) {}
    virtual std::vector<WatchSpec> watches() const { return {}; }
    virtual void adopt(AdoptOutcome &) {}

protected:
    Store &store_;
};

} // namespace vb

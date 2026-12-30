#pragma once

// Internal declarations shared by the deviceservice.cpp compilation units.
// All DeviceService methods remain owned by the public deviceservice.h header;
// only the helpers that cross those units are declared here.
// Everything is confined to the scheduler's Devices lane (except stateless
// places/locations diagnostics reads), matching deviceservice.h.

#include "backendtypes.h"
#include "fileentry.h"
#include "cancel.h"
#include "deviceservice.h"
#include "mountinfo.h"
#include "mountpoint.h"
#include "reply.h"

#include <QCoreApplication>
#include <QDBusArgument>
#include <QDBusConnection>
#include <QHash>
#include <QJsonArray>
#include <QJsonObject>
#include <QObject>
#include <QString>
#include <QVariantList>
#include <QVector>

#include <chrono>
#include <condition_variable>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>

#undef signals
#include <gio/gio.h>

namespace vb::filemanager::deviceinternal {

// systemd / D-Bus constants and timeouts (deviceservice_mountpoint.cpp).
extern const char *const kSystemdService;
extern const char *const kSystemdRoot;
extern const char *const kSystemdManagerInterface;
extern const char *const kSystemdUnitInterface;
extern const char *const kSystemdMountInterface;
extern const char *const kSystemdAutomountInterface;
extern const char *const kDBusPropertiesInterface;
extern const char *const kDBusService;
extern const char *const kDBusRoot;
extern const char *const kDBusInterface;
int mountAuthTimeout();
int mountJobTimeout();

// UDisks2 interface names (deviceservice_udisks.cpp).
extern const char *const kUDisksService;
extern const char *const kUDisksRoot;
extern const char *const kObjectManagerInterface;
extern const char *const kUDisksBlockInterface;
extern const char *const kUDisksFilesystemInterface;
extern const char *const kUDisksEncryptedInterface;
extern const char *const kUDisksDriveInterface;
extern const char *const kUDisksAtaInterface;
extern const char *const kUDisksNvmeInterface;
extern const char *const kUDisksPropertiesInterface;
extern const char *const kUDisksPartitionInterface;

// UDisks2 / mountinfo core (deviceservice_udisks.cpp).
QString variantText(const QVariant &value);
QStringList variantStrings(const QVariant &value);
QVariantMap readVariantMap(const QDBusArgument &argument);

struct ManagedObject {
  QString path;
  QHash<QString, QVariantMap> interfaces;
};

struct UDisksReply {
  bool ok = false;
  bool cancelled = false;
  QString error;
  QString errorName;
  QVariantList arguments;
};

UDisksReply callUDisks(const QString &objectPath, const QString &interface,
                       const QString &method, const QVariantList &arguments,
                       const CancelToken &cancel, int timeoutMs = 180000);
QString udisksErrorMessage(const UDisksReply &reply, const QString &fallback);

using vb::filemanager::MountEntry;
QVector<MountEntry> mountEntries();
bool removableBlockDevice(const QString &devicePath);
QString canonicalBlockPath(const QString &device);
QString mountPointForDevice(const QString &device);
QString mountOptionsForPath(const QString &path);

struct UDisksConfigItem {
  QString type;
  QVariantMap properties;
  bool fstab = false;
  bool valid = false;
  QString parseError;
  QString fsname;
  QString dir;
  QString fsType;
  QString opts;
  int freq = 0;
  int passno = 0;
};

struct UDisksBlockInfo {
  QString objectPath;
  QString device;
  QString drivePath;
  QString idType;
  QString label;
  QString partLabel;
  QString uuid;
  QString partUuid;
  QString model;
  QString cleartextDevice;
  QStringList mountPoints;
  QVector<UDisksConfigItem> configuration;
  double size = 0;
  bool readOnly = false;
  bool hasFilesystem = false;
  bool hasEncrypted = false;
  bool hasPartition = false;
  bool removable = false;
  bool hotplug = false;
};

struct UDisksDriveInfo {
  QString objectPath;
  QString model;
  QString vendor;
  QString serial;
  QString revision;
  QString connectionBus;
  QString state;
  double size = 0;
  bool removable = false;
  bool mediaRemovable = false;
  bool hotplug = false;
  bool rotational = false;
  bool readOnly = false;
  bool canPowerOff = false;
  bool hasAta = false;
  bool hasNvme = false;
  bool smartSupported = false;
  bool smartSupportedKnown = false;
  bool smartEnabled = false;
  bool smartEnabledKnown = false;
};

struct UDisksSnapshot {
  QVector<UDisksBlockInfo> blocks;
  QHash<QString, int> byPath;
  QHash<QString, int> byDevice;
  QHash<QString, UDisksDriveInfo> drives;
};

int findBlockIndex(const UDisksSnapshot &snapshot, const QString &reference);
UDisksSnapshot readUDisksSnapshot(const CancelToken &cancel);

// Metadata shared by mounted and unmounted rows so a device keeps the same
// removable flag and stable identity across mount and reboot.
struct BlockInfo {
  bool removable = false;
  QString label;
  QString uuid;
  QString partUuid;
};
QJsonArray unmountedDevices(const CancelToken &cancel,
                            QHash<QString, BlockInfo> *all,
                            const UDisksSnapshot &snapshot);
bool systemMount(const QString &path, const QByteArray &fsType);
bool networkFilesystem(const QByteArray &type);

// Drive health (deviceservice_health.cpp).
struct ResolvedHealthTarget {
  QString drivePath;
  QString family;
  QString state = QStringLiteral("unavailable");
  QString reason;
};
ResolvedHealthTarget healthTargetForReference(const UDisksSnapshot &snapshot,
                                              const QString &reference);
QJsonObject healthTargetJson(const ResolvedHealthTarget &target);

struct HealthContext {
  QString device;
  QString drive;
  QString family;
  QString state = QStringLiteral("ready");
  QString reason;
};
bool resolveHealthContext(const QJsonObject &request, const CancelToken &cancel,
                          HealthContext *out, QString *errorCode,
                          QString *errorMessage);
QJsonObject healthBaseResult(const HealthContext &context, const QString &state,
                             const QString &reason);
QJsonObject healthErrorResult(const HealthContext &context,
                              const UDisksReply &reply, const QString &fallback);
QJsonObject readHealthOverview(const HealthContext &context,
                               const CancelToken &cancel);
void mergeHealthDetail(QJsonObject *overview, const QJsonObject &detail);
QJsonArray healthMetrics(const QJsonObject &result);
QString formatCelsius(double kelvin);
std::optional<qulonglong> unsignedProperty(const QVariantMap &props, const QString &key);
std::optional<qint64> signedProperty(const QVariantMap &props, const QString &key);
std::optional<double> doubleProperty(const QVariantMap &props, const QString &key);
std::optional<bool> boolProperty(const QVariantMap &props, const QString &key);
struct NvmeAttributeDetails {
  QJsonArray attributes;
  std::optional<qulonglong> percentUsed;
  std::optional<qulonglong> availableSpare;
  std::optional<qulonglong> availableSpareThreshold;
  std::optional<qulonglong> mediaErrors;
};
NvmeAttributeDetails parseNvmeAttributes(const QVariantMap &attrs);
QVariantMap parsePropertyMap(const QVariant &value);
QJsonArray parseAtaAttributes(const QVariant &value, int *failingCount,
                              int *reportedCount);

// Volume monitor / network places (deviceservice_network.cpp).
template <typename F>
auto onMonitorThread(F read, QObject *context = QCoreApplication::instance()) {
  using Result = decltype(read());
  struct State {
    std::mutex mutex;
    std::condition_variable ready;
    bool done = false;
    Result value{};
  };
  auto state = std::make_shared<State>();
  if (context == nullptr)
    return Result{};

  QMetaObject::invokeMethod(
      context,
      [state, read] {
        Result result = read();
        std::lock_guard lock(state->mutex);
        state->value = std::move(result);
        state->done = true;
        state->ready.notify_all();
      },
      Qt::QueuedConnection);

  std::unique_lock lock(state->mutex);
  if (!state->ready.wait_for(lock, std::chrono::seconds(1),
                             [&] { return state->done; }))
    return Result{};
  return std::move(state->value);
}

bool networkScheme(const QString &scheme);
struct NetworkSnapshot {
  bool available = false;
  QStringList schemes;
  QJsonArray connected;
  QJsonArray discovered;
};
NetworkSnapshot networkSnapshot(GVolumeMonitor *monitor);
QJsonArray volumeSnapshot(GVolumeMonitor *monitor);
QJsonArray gvfsDevices(QJsonArray devices, const CancelToken &cancel);
QString gvfsMountUri(const QString &uri, const QString &username,
                     const QString &password, const CancelToken &cancel,
                     QString *error);
bool gvfsUnmountUri(const QString &uri, const CancelToken &cancel,
                    QString *error);

// GVfs admin:/// session (deviceservice_admin.cpp).
struct AdminSession {
  GFile *file = nullptr;
  GMount *mount = nullptr;
  // Diagnostic progress for the window's operation toast. Session state is
  // otherwise only the mount; the sink belongs to the backend.
  std::function<void(const QJsonObject &)> events;

  ~AdminSession() {
    g_clear_object(&mount);
    g_clear_object(&file);
  }
};
QString adminVirtualRoot();
bool adminRelativePath(const QString &raw, QString *relative);
bool ensureAdminMounted(AdminSession &session, QString *error,
                        const CancelToken &cancel);
void unmountAdmin(AdminSession &session);
QString takeGError(GError **error, const QString &fallback);
extern const char *const kAdminAttributes;
QString adminUriForPath(const QString &path);
QString adminChildPath(const QString &parent, const QString &name);
bool validAdminName(const QString &name);
GFile *adminGFile(const QString &path);
GFile *mutationGFile(const QString &path);
GFileInfo *queryAdminFile(GFile *file, bool follow, const CancelToken &cancel, QString *error);
bool adminEntryAt(AdminSession &session, const QString &path,
                  ListingEntry *entry, QString *error, const CancelToken &cancel);
EntryFacts adminEntryFacts(const QString &path, const QString &name,
                           GFileInfo *info, const CancelToken &cancel);
QJsonObject adminEntry(const QString &path, const QString &name,
                       GFileInfo *info, const CancelToken &cancel);
bool deleteAdminTree(GFile *file, const CancelToken &cancel, qint64 *files,
                     qint64 *folders, QString *error, int depth = 0);
bool copyAdminTree(GFile *source, GFile *target, const CancelToken &cancel,
                   qint64 *files, qint64 *folders, QString *error, int depth = 0);
bool adminPathExists(const QString &path, const CancelToken &cancel);
QString uniqueAdminTarget(const QString &directory, const QString &name,
                          bool copyTag, const CancelToken &cancel);
ListingEntry adminListingEntry(const QString &path, const QString &name,
                               GFileInfo *info, const CancelToken &cancel);
vb::Result<ListingResult> adminListResult(AdminSession &session,
                                          const QString &path, bool showHidden,
                                          const CancelToken &cancel);
vb::Result<StatResult> adminStatResult(AdminSession &session,
                                       const QString &path,
                                       const CancelToken &cancel);
vb::Result<CapabilitiesResult> adminCapabilitiesResult(AdminSession &session,
                                                        const QString &path,
                                                        const CancelToken &cancel);
vb::Result<SetExecutableResult> adminSetExecutableResult(AdminSession &session,
                                                         const QString &path,
                                                         bool executable,
                                                         const CancelToken &cancel);
vb::Result<UsageResult> adminUsageResult(AdminSession &session,
                                         const QString &path,
                                         const CancelToken &cancel);
struct AdminUsage {
  qint64 bytes = 0;
  int files = 0;
  int folders = 0;
  int visited = 0;
  bool truncated = false;
};
void walkAdminUsage(AdminSession &session, const QString &path,
                    AdminUsage &usage, const CancelToken &cancel,
                    int depth = 0);
Reply adminSearchResult(AdminSession &session, const QString &root,
                        const QString &query, bool showHidden, int limit,
                        const CancelToken &cancel);
bool adminOpenPath(AdminSession &session, const QString &path, QString *error,
                   const CancelToken &cancel);
vb::Result<EntryOperationResult> adminMkdirResult(AdminSession &session,
                                                  const QString &path,
                                                  const CancelToken &cancel);
vb::Result<EntryOperationResult> adminNewFileResult(AdminSession &session,
                                                    const QString &path,
                                                    const CancelToken &cancel);
vb::Result<EntryOperationResult> adminRenameResult(AdminSession &session,
                                                   const QString &path,
                                                   const QString &name,
                                                   const CancelToken &cancel);
vb::Result<DeleteResult> adminRemoveResult(AdminSession &session,
                                           const DeleteRequest &request,
                                           const QJsonValue &id,
                                           const CancelToken &cancel);
vb::Result<TransferResult> adminCopyResult(AdminSession &session,
                                           const TransferRequest &request,
                                           const QJsonValue &id,
                                           const CancelToken &cancel);

// Mount point D-Bus types (deviceservice_mountpoint.cpp).
struct MountPointFstabItem {
  QString type;
  QVariantMap properties;
};
struct MountPointSystemdProperty {
  QString name;
  QDBusVariant value;
};
using MountPointSystemdProperties = QList<MountPointSystemdProperty>;
struct MountPointAuxUnit {
  QString name;
  MountPointSystemdProperties properties;
};
using MountPointAuxUnits = QList<MountPointAuxUnit>;

// Mount verbs (deviceservice_mountpoint.cpp / deviceservice_mountpoint_ops.cpp).
void registerMountPointDBusTypes();

// Shared mount-point policy helpers (deviceservice_mountpoint*.cpp).
struct FstabEntryData {
  QString fsname;
  QString dir;
  QString fsType;
  QString opts;
  int freq = 0;
  int passno = 0;
};
struct MountConfigAnalysis {
  bool hasManaged = false;
  UDisksConfigItem managedItem;
  FstabEntryData managed;
  bool conflict = false;
  QString code;
  QString message;
};
struct ResolvedMountDevice {
  bool ok = false;
  bool cancelled = false;
  int blockIndex = -1;
  UDisksBlockInfo block;
  QString stable;
  QString code;
  QString message;
  MountConfigAnalysis analysis;
};
struct PathCheck {
  bool ok = true;
  QString code;
  QString message;
};
struct MountInspection {
  bool ok = true;
  QString code;
  QString message;
  bool mountedAtTarget = false;
  bool mountedElsewhere = false;
  QString mountedPath;
  QVector<MountEntry> targetMounts;
  QVector<MountEntry> deviceMounts;
};
struct SystemdUnitState {
  bool ok = true;
  bool exists = false;
  bool cancelled = false;
  bool timedOut = false;
  QString errorName;
  QString error;
  QString unitPath;
  QString loadState;
  QString activeState;
  QString subState;
  QString fragmentPath;
  QString sourcePath;
  QVariantMap mountProps;
  QVariantMap automountProps;
};
struct SystemdListedUnit {
  QString name;
  QString unitPath;
  QString description;
  QString loadState;
  QString activeState;
  QString subState;
};
struct ExistingMountUnit {
  QString name;
  QString what;
  QString where;
  QString options;
  QString type;
  bool enabled = false;
};
struct ExistingMountUnitSearch {
  QVector<ExistingMountUnit> units;
  bool cancelled = false;
  QString error;
};
struct UnitFileMountFields {
  QString what;
  QString where;
  QString type;
  QString options;
};
struct MountStartResult {
  bool mounted = false;
  bool timedOut = false;
  QString code;
  QString message;
};
struct MountStartOutcome {
  bool mounted = false;
  bool timedOut = false;
  bool authorization = false;
  bool dismissed = false;
  bool denied = false;
  QString code;
  QString message;
};
struct MountRestoreOutcome {
  bool restored = false;
  QString message;
};
struct ConfigWriteOutcome {
  bool ok = false;
  bool saved = false;
  QString code;
  QString message;
};
struct ReloadOutcome {
  bool ok = false;
  QString code;
  QString message;
};
struct UnmountOutcome {
  bool ok = false;
  QString code;
  QString message;
};
struct DBusCallResult {
  bool ok = false;
  bool cancelled = false;
  bool timedOut = false;
  QString errorName;
  QString error;
  QVariantList args;
};
struct ClassifiedDBusError {
  QString code;
  QString message;
  bool authorization = false;
  bool timeout = false;
  bool dismissed = false;
  bool denied = false;
  bool busy = false;
};
DBusCallResult callDBusAsync(const QString &service, const QString &path,
                             const QString &iface, const QString &method,
                             const QVariantList &args, int timeoutMs,
                             const CancelToken *cancel = nullptr,
                             bool allowCancellation = false);
ClassifiedDBusError classifyDBusError(const DBusCallResult &reply,
                                      const QString &stage,
                                      const QString &fallback);
QJsonObject structuredFailure(const QString &code, const QString &message,
                              bool saved, const QJsonObject &extra = {});
Reply structuredFailureReply(const QString &code, const QString &message,
                             bool saved, const QJsonObject &extra = {});
DBusCallResult getAllProperties(const QString &path, const QString &interface,
                                int timeoutMs, const CancelToken *cancel = nullptr,
                                bool allowCancellation = false);
QVariantMap propertyMapReply(const DBusCallResult &reply);
QString propertyText(const QVariantMap &props, const char *key);
QByteArray nulTerminatedBytes(const QString &value);
bool fstabDataFromConfig(const UDisksConfigItem &item, FstabEntryData *out);
bool sameFstabData(const FstabEntryData &left, const FstabEntryData &right);
QVariantMap fstabPropertyMap(const FstabEntryData &entry);
MountPointFstabItem dbusFstabItem(const FstabEntryData &entry);
MountConfigAnalysis analyzeMountConfig(const UDisksSnapshot &snapshot,
                                        int blockIndex, const QString &target,
                                        bool strictDevice);
ResolvedMountDevice resolveMountDevice(const QJsonObject &request,
                                       const CancelToken &cancel);
PathCheck pathFailure(const QString &code, const QString &message);
PathCheck checkTrustedDestination(const QString &target, bool mountedHere);
PathCheck checkMoveSourcePath(const QString &path);
bool mountSourceMatchesDevice(const MountEntry &entry, const UDisksBlockInfo &block);
MountInspection inspectMountState(const QString &target, const UDisksBlockInfo &block);
QString restoreMountOptions(const MountEntry &entry);
SystemdUnitState querySystemdUnit(const QString &unitName,
                                  const CancelToken *cancel = nullptr,
                                  bool allowCancellation = false);
bool listSystemdUnits(QVector<SystemdListedUnit> *out, const CancelToken *cancel,
                      bool allowCancellation, DBusCallResult *failure = nullptr);
bool whatMatchesDevice(const QString &what, const UDisksBlockInfo &block,
                       const QString &uuid);
ExistingMountUnitSearch existingMountUnits(const UDisksBlockInfo &block,
                                           const CancelToken *cancel,
                                           bool allowCancellation = false);
PathCheck systemdFailure(const QString &unitName, const QString &errorName,
                         const QString &error, bool cancelled, bool timedOut);
PathCheck checkSystemdConflicts(const QString &targetUnitName,
                                const QString &oldUnitName,
                                const QString &target,
                                const UDisksBlockInfo &block,
                                const FstabEntryData *oldManaged,
                                const CancelToken *cancel);
bool parseMountSettings(const QJsonObject &request,
                        mountpoint::MountSettings *out, QString *error);
bool requestHasMountSettings(const QJsonObject &request);
bool mountVerifiedAt(const UDisksBlockInfo &block, const QString &target);
uint systemdJobId(const QString &jobPath);
MountStartResult waitForSystemdMount(const QString &unitName,
                                     const QString &jobPath,
                                     const UDisksBlockInfo &block,
                                     const QString &target);
MountStartOutcome startGeneratedMount(const QString &unitName,
                                      const UDisksBlockInfo &block,
                                      const QString &target);
MountRestoreOutcome restorePreviousMount(const QString &oldPath,
                                         const UDisksBlockInfo &block,
                                         const QString &restoreType,
                                         const QString &restoreOptions);
bool fstabConfigPresent(const UDisksBlockInfo &originalBlock,
                        const FstabEntryData &desired);
bool waitForFstabConfig(const UDisksBlockInfo &block,
                        const FstabEntryData &desired,
                        const CancelToken &cancel);
ConfigWriteOutcome saveFstabConfiguration(const UDisksBlockInfo &block,
                                          const MountConfigAnalysis &analysis,
                                          const FstabEntryData &desired);
QStringList normalizedMountOptionTokens(const QString &options);
bool mountOptionsEquivalent(const QString &left, const QString &right);
bool generatedUnitMatches(const SystemdUnitState &state, const QString &target,
                          const UDisksBlockInfo &block,
                          const QString &desiredOptions,
                          bool requireOptions);
bool verifyGeneratedUnit(const QString &unitName, const QString &target,
                         const UDisksBlockInfo &block,
                         const QString &desiredOptions,
                         bool requireOptions, int attempts, int delayMs);
ReloadOutcome reloadSystemdAndVerify(const QString &unitName,
                                     const QString &target,
                                     const UDisksBlockInfo &block,
                                     const QString &desiredOptions,
                                     bool beforeExisted);
UnmountOutcome unmountForMove(const UDisksBlockInfo &block);

} // namespace vb::filemanager::deviceinternal

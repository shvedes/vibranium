#pragma once

#include "fileentry.h"
#include "gitservice.h"
#include "reply.h"

#include <vb/ipc/result.h>

#include <QByteArray>
#include <QHash>
#include <QJsonObject>
#include <QJsonValue>
#include <QString>
#include <QStringList>
#include <QVariantMap>
#include <QVector>

#include <functional>
#include <optional>
#include <variant>

// Typed requests, results and events for the File Manager listing family
// (`list` and `unwatch`). The service and lane fill these values; only the
// external JSON transport and the parity test serialize them.

using BackendError = vb::BackendError;

struct ListingPattern {
    quint32 type = 0; // 0 glob, 1 MIME, 2 legacy case-insensitive glob
    QString pattern;
};

struct ListingOrder {
    QString key = QStringLiteral("name");
    bool descending = false;
    bool foldersFirst = true;
    bool hiddenLast = false;
    QVector<ListingPattern> patterns;
    qint64 minSize = -1;
    qint64 maxSize = -1;
    bool active = false;

    QString stamp() const;
};

struct ListingPathIdentity {
    // Text selected by requestFieldText("path"): the decoded pathKey when the
    // key is present, otherwise the display text of the path field.
    QString requested;
    // The raw string in the `path` field, used only for the legacy lane rule
    // that sends a URI-looking path to the Network lane.
    QString pathFieldString;
    enum class LocalState { Ready, InvalidKey, InvalidField };
    LocalState localState = LocalState::InvalidField;
    QByteArray rawPath;
};

struct ListingRequest {
    ListingPathIdentity path;
    bool showHidden = false;
    QString username;
    QString password;
    bool stream = false;
    QString watchSlot;
    enum class CursorState { Absent, Valid, Invalid };
    CursorState cursorState = CursorState::Absent;
    QByteArray cursorPath;
    QString snapshot;
    qint64 limit = 20000;
    ListingOrder order;
    QString replaceKey;
    bool interactive = true;
};

struct UnwatchRequest {
    QString watchSlot;
    QString replaceKey;
    bool interactive = true;
};

using ListingCommandRequest = std::variant<ListingRequest, UnwatchRequest>;

struct ListingEntry {
    EntryFacts facts;
    // Standard listings include isRegular; local entries also carry pathKey
    // because only their raw path bytes have a local key. Admin and remote
    // entries keep their display path as identity.
    bool standard = true;
    bool hasPending = false;
    bool pending = false;
    bool hasRequestId = false;
    QJsonValue requestId;
    bool hasOutputPath = false;
    QString outputPath;
};

struct ListingStats {
    qint64 folders = 0;
    qint64 files = 0;
    qint64 bytes = 0;
};

enum class ListingSource { Local, Remote, Admin };

struct ListingResult {
    ListingSource source = ListingSource::Local;
    QVector<ListingEntry> entries;
    // False for a streamed local/remote listing: the rows were delivered as
    // `entries` batches before the terminal reply.
    bool hasEntries = true;
    QString path;
    QString pathKey;
    QString name;
    QString parent;
    QString parentKey;
    QString rootKey;
    QString owner;
    QString group;
    bool streamed = false;
    bool truncated = false;
    bool hasMore = false;
    QString snapshot;
    QString cursor;
    bool ordered = false;
    bool filtered = false;
    bool showHidden = false;
    bool writable = false;
    bool inGitRepo = false;
    QString writableReason;
    QString writableState;
    qint64 freeBytes = -1;
    qint64 totalBytes = -1;
    ListingStats stats;
};

struct UnwatchResult {};

using ListingCommandResult = std::variant<ListingResult, UnwatchResult, BackendError>;

struct ListingBatch {
    QVector<ListingEntry> entries;
};

using ListingChunkSink = std::function<void(ListingBatch)>;

struct ListingBatchEvent {
    QJsonValue id;
    QVector<ListingEntry> entries;
};

struct SearchBatchEvent {
    QJsonValue id;
    QVector<EntryFacts> entries;
};

using SearchBatchSink = std::function<void(const SearchBatchEvent &event)>;

struct ListingChangedEvent {
    QString path;
    QString pathKey;
    bool hasUpdate = false;
    QVector<ListingEntry> entries;
    QStringList removed;
    bool hasFreeBytes = false;
    qint64 freeBytes = 0;
};

struct ListingStagedOutputsEvent {
    QString path;
    QString pathKey;
    QVector<ListingEntry> entries;
};

using ListingServiceEvent = std::variant<ListingChangedEvent, ListingStagedOutputsEvent>;

// JSON boundary adapters. Service code never builds request or reply JSON.
std::optional<ListingCommandRequest> listingCommandFromJson(const QJsonObject &request);
std::optional<ListingCommandRequest> listingCommandFromVariant(const QString &command,
                                                               const QVariantMap &args);
qsizetype listingRequestWireSize(const ListingCommandRequest &request);

QByteArray listingResultToJson(const ListingResult &result);
QByteArray listingEntriesBodyJson(const QVector<ListingEntry> &entries);
QByteArray listingBatchEventJsonLine(const ListingBatchEvent &event);
QJsonObject listingEntryToJsonObject(const ListingEntry &entry);
QJsonObject searchEntryToJsonObject(const EntryFacts &facts);
QJsonObject listingBatchEventToJsonObject(const ListingBatchEvent &event);
QJsonObject listingServiceEventToJsonObject(const ListingServiceEvent &event);
Reply listingCommandResultToReply(const ListingCommandResult &result);

bool listingEntryEquals(const ListingEntry &a, const ListingEntry &b);

// Typed requests, results and operation metadata for the File Manager stat
// and file-operations family (`stat`, `capabilities`, `usage`, create/rename/
// chmod, conflicts, copy/move, trash/restore/empty/delete/shred).

struct OperationPathField {
    QString requested;
    QString fieldString;
    enum class LocalState { Ready, InvalidKey, InvalidField };
    LocalState localState = LocalState::InvalidField;
    QByteArray rawPath;
};

struct OperationPathValue {
    QString display;
    bool valid = false;
    QByteArray rawPath;
};

struct StatRequest {
    OperationPathField path;
    bool countChildren = false;
    QString username;
    QString password;
    QString replaceKey;
    bool interactive = true;
};

struct CapabilitiesRequest {
    OperationPathField path;
    QString replaceKey;
    bool interactive = true;
};

struct UsageRequest {
    OperationPathField path;
    QString replaceKey;
    bool interactive = true;
};

struct CreateEntryRequest {
    OperationPathField path;
    bool file = false;
    QString replaceKey;
    bool interactive = true;
};

struct RenameEntryRequest {
    OperationPathField path;
    QString name;
    QString replaceKey;
    bool interactive = true;
};

struct SetExecutableRequest {
    OperationPathField path;
    bool executable = false;
    QString replaceKey;
    bool interactive = true;
};

struct ConflictsRequest {
    OperationPathField destination;
    QVector<OperationPathValue> sources;
    QString replaceKey;
    bool interactive = true;
};

struct TransferRequest {
    bool moveCommand = false;
    bool cutFlag = false;
    bool overwrite = false;
    // Source keys (or display paths) to replace individually. The legacy
    // overwrite flag above still replaces every conflicting source.
    QStringList overwritePaths;
    // Source keys (or display paths) to leave untouched and omit from the
    // transfer.
    QStringList skipPaths;
    OperationPathField destination;
    QVector<OperationPathValue> sources;
    QHash<QString, QString> renames;
    QString replaceKey;
    bool interactive = true;

    bool cut() const { return moveCommand || cutFlag; }
};

struct TrashRequest {
    QVector<OperationPathValue> paths;
    QString replaceKey;
    bool interactive = true;
};

struct TrashListRequest {
    QString replaceKey;
    bool interactive = true;
};

struct RestoreTrashRequest {
    QVector<OperationPathValue> paths;
    QString replaceKey;
    bool interactive = true;
};

struct EmptyTrashRequest {
    QString replaceKey;
    bool interactive = true;
};

struct DeleteRequest {
    QVector<OperationPathValue> paths;
    QString replaceKey;
    bool interactive = true;
};

// GNU coreutils shred over local regular files. The options mirror the tool's
// own switches; the dialog's defaults (3 passes, remove with wipesync) arrive
// explicitly from the frontend. `size` and `randomSource` are empty when the
// user leaves the optional fields blank.
struct ShredRequest {
    QVector<OperationPathValue> paths;
    int iterations = 3;
    bool zero = false;
    bool remove = true;
    QString removeMode = QStringLiteral("wipesync");
    QString size;
    QString randomSource;
    bool force = false;
    bool exact = false;
    QString replaceKey;
    bool interactive = true;
};

using StatOperationRequest = std::variant<
    StatRequest, CapabilitiesRequest, UsageRequest, CreateEntryRequest,
    RenameEntryRequest, SetExecutableRequest, ConflictsRequest, TransferRequest,
    TrashRequest, TrashListRequest, RestoreTrashRequest, EmptyTrashRequest,
    DeleteRequest, ShredRequest>;

struct OperationSummary {
    qint64 files = 0;
    qint64 folders = 0;
    qint64 bytes = 0;
    bool exact = true;
    qint64 durationMs = 0;
    double averageBytesPerSecond = 0.0;
};

OperationSummary operationSummaryTyped(qint64 files, qint64 folders = 0, qint64 bytes = 0,
                                       qint64 durationMs = 0, bool exact = true);

enum class StatSource { Local, Remote, Admin };

struct StatResult {
    StatSource source = StatSource::Local;
    ListingEntry entry;
    QString parent;
    QString parentKey;
    QString canonical;
    qint64 inode = 0;
    qint64 links = 0;
    qint64 accessed = 0;
    bool hasChildCount = false;
    qint64 childCount = 0;
    bool hasGit = false;
    GitInfo git;
};

struct CapabilitiesResult {
    QString path;
    bool isDir = false;
    bool readable = false;
    bool includeAccessReasons = false;
    QString readReason;
    bool traversable = false;
    QString traverseReason;
    bool create = false;
    QString createState;
    QString createReason;
    bool rename = false;
    QString renameState;
    QString renameReason;
    bool remove = false;
    QString removeState;
    QString removeReason;
    bool writable = false;
};

struct UsageResult {
    QString path;
    bool hasPathKey = false;
    QString pathKey;
    qint64 bytes = 0;
    qint64 files = 0;
    qint64 folders = 0;
    bool truncated = false;
};

struct EntryOperationResult {
    ListingEntry entry;
};

struct SetExecutableResult {
    QString path;
    bool hasPathKey = false;
    QString pathKey;
    quint32 mode = 0;
    QString octal;
    QString permissions;
    bool executable = false;
};

struct ConflictItem {
    QString path;
    bool hasPathKey = false;
    QString pathKey;
    QString name;
    QString target;
    bool hasTargetKey = false;
    QString targetKey;
    bool isDir = false;
    qint64 size = 0;
};

struct ConflictsResult {
    QString destination;
    bool hasDestinationKey = false;
    QString destinationKey;
    QVector<ConflictItem> conflicts;
    bool cancelled = false;
};

struct OperationFailure {
    QString path;
    bool hasPathKey = false;
    QString pathKey;
    QString message;
    bool hasRecoveryPathKey = false;
    QString recoveryPathKey;
    bool hasCounts = false;
    qint64 files = 0;
    qint64 folders = 0;
};

struct TransferResult {
    QStringList targets;
    bool hasTargetKeys = false;
    QStringList targetKeys;
    QVector<OperationFailure> failed;
    QStringList skipped;
    bool moved = false;
    bool hasMoved = false;
    bool cancelled = false;
    qint64 bytes = 0;
    bool hasBytes = false;
    OperationSummary summary;
    bool hasSummary = true;
    bool hasNotice = false;
    bool notice = false;
};

struct TrashResult {
    QStringList trashed;
    QVector<OperationFailure> failed;
    bool cancelled = false;
    OperationSummary summary;
    bool hasSummary = true;
    bool hasNotice = false;
    bool notice = false;
};

struct TrashEntry {
    ListingEntry entry;
    QString trashPath;
    QString originalPath;
    QString originalPathKey;
    qint64 deleted = 0;
};

struct TrashListResult {
    QVector<TrashEntry> entries;
    qint64 count = 0;
};

struct RestoreTrashResult {
    QStringList restored;
    QVector<OperationFailure> failed;
    bool cancelled = false;
    OperationSummary summary;
    bool hasNotice = false;
    bool notice = false;
};

struct EmptyTrashResult {
    qint64 removed = 0;
    QVector<OperationFailure> failed;
    qint64 failedFiles = 0;
    qint64 failedFolders = 0;
    bool cancelled = false;
    OperationSummary summary;
    bool hasNotice = false;
    bool notice = false;
};

struct DeleteResult {
    QStringList deleted;
    QVector<OperationFailure> failed;
    bool cancelled = false;
    OperationSummary summary;
    bool hasNotice = false;
    bool notice = false;
};

struct ShredResult {
    QStringList shredded;
    QVector<OperationFailure> failed;
    bool cancelled = false;
    OperationSummary summary;
    bool hasNotice = false;
    bool notice = false;
};

using StatOperationResult = std::variant<
    StatResult, CapabilitiesResult, UsageResult, EntryOperationResult,
    SetExecutableResult, ConflictsResult, TransferResult, TrashResult,
    TrashListResult, RestoreTrashResult, EmptyTrashResult, DeleteResult,
    ShredResult, BackendError>;

std::optional<StatOperationRequest> statOperationCommandFromJson(const QJsonObject &request);
std::optional<StatOperationRequest> statOperationCommandFromVariant(const QString &command,
                                                                     const QVariantMap &args);
qsizetype statOperationRequestWireSize(const StatOperationRequest &request);
QString statOperationCommand(const StatOperationRequest &request);
QString statOperationReplaceKey(const StatOperationRequest &request);
bool statOperationInteractive(const StatOperationRequest &request);
bool statOperationUsesAdminSession(const StatOperationRequest &request);
bool statOperationTouchesRemote(const StatOperationRequest &request);
QString statOperationPathFieldString(const StatOperationRequest &request);
QString operationScalarDisplay(const StatOperationRequest &request);
QStringList operationPathListDisplay(const StatOperationRequest &request);
QStringList operationSourceListDisplay(const StatOperationRequest &request);
QString operationDestinationDisplay(const StatOperationRequest &request);
QJsonObject statOperationResultToJsonObject(const StatOperationResult &result);
Reply statOperationResultToReply(const StatOperationResult &result);

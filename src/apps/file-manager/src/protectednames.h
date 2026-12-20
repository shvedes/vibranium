#pragma once

#include <QByteArray>
#include <QString>

// Conventional files and directories that Bulk Rename refuses to move or
// create. The policy is intentionally a curated list of established names and
// narrow patterns: it is not a hidden-file rule, an extension rule or a
// source-file rule.
//
// Matching is case-sensitive except for the small project-metadata family
// whose lower-case spellings are equally established (readme.md, license,
// changelog.md and the like). Returns an empty string when the name is not
// protected; otherwise a short reason suitable for a tooltip.
QString protectionReason(const QByteArray &name, bool directory);

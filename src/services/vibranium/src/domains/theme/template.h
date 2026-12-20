#pragma once

// The C++ theme-template engine: palette-derived format variants, pipe
// operations (alpha, lightness, dim/pop, RGB/HSL/HWB edits), block
// directives, and the same warnings and byte output as the former awk
// renderer (pinned by tests/shell/fixtures/template-golden).

#include <map>
#include <string>
#include <vector>

namespace vb::theme {

using Substitutions = std::map<std::string, std::string>;

// Formats a number the way awk's CONVFMT (%.6g) does. Used for the rgb
// alpha field, the only place the template output contains a non-integer
// computed value.
std::string formatAwkNumber(double value);

// One template file and the output path assigned to it.
struct TemplateJob {
    std::string templatePath;
    std::string outputPath;
};

// Renders jobs in order in one engine session. Block state is carried
// across files (with the unterminated-block guard) exactly as the awk
// renderer's single process did.
bool renderTemplates(const Substitutions &subs, const std::vector<TemplateJob> &jobs, std::string *error);

// Low-level file interface matching the old awk argv:
//   subsFile   lines "key\x01value"
//   outmapFile lines "templatePath\x01outputPath"
//   templatePaths named template files to render in order.
bool renderTemplateFiles(const std::string &subsFile, const std::string &outmapFile,
                         const std::vector<std::string> &templatePaths, std::string *error);

} // namespace vb::theme

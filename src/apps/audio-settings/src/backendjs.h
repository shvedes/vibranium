#pragma once

#include <QJSValue>

class QJSEngine;

namespace vb::audio {

struct GraphEvent;
QJSValue graphEventToJsValue(QJSEngine *engine, const GraphEvent &event);

} // namespace vb::audio

#pragma once

#include <QByteArray>
#include <QString>

namespace vb {

// Offers the PNG bytes through org.vibranium.Clipboard1.OfferAndSelect on
// the session bus, passing a pipe carrying the PNG and waiting for the
// reply (the stored row id). Returns true only when the clipboard service
// owns its bus name, reads the pipe, stores the capture and makes it the
// current selection. Any other outcome -- service absent, call error,
// oversize/declined offer -- returns false with a diagnostic in detail.
bool tryOfferClipboard(const QByteArray &pngBytes, QString *detail);

} // namespace vb

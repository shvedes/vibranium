#include "portal_response_receiver.h"

void PortalResponseReceiver::onResponse(uint response, const QVariantMap &responseResults)
{
    if (received)
        return;
    received = true;
    responseCode = response;
    results = responseResults;
    emit done();
}

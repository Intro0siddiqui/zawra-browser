# ZawraNative networking layer for the GLib/WPE port.
# Replaces upstream platform/Soup.cmake: no libsoup headers or linkage.
# HTTP/HTTPS transport is z-net (NetworkDataTaskZNet), storage is BrowserDB,
# cookies/HSTS/proxy/auth state lives in ZawraNetworkSession and
# NetworkStorageSession, public suffixes come from libpsl.

list(APPEND WebCore_PRIVATE_INCLUDE_DIRECTORIES
    "${WEBCORE_DIR}/platform/network/soup"
)

list(APPEND WebCore_UNIFIED_SOURCE_LIST_FILES
    "platform/SourcesZawraNet.txt"
)

list(APPEND WebCore_PRIVATE_FRAMEWORK_HEADERS
    platform/network/soup/AuthenticationChallenge.h
    platform/network/soup/CertificateInfo.h
    platform/network/soup/CredentialSoup.h
    platform/network/soup/GUniquePtrSoup.h
    platform/network/soup/ResourceError.h
    platform/network/soup/ResourceRequest.h
    platform/network/soup/ResourceResponse.h
    platform/network/soup/ZawraNetworkProxySettings.h
    platform/network/soup/ZawraNetworkSession.h
)

list(APPEND WebCore_LIBRARIES PkgConfig::PSL)

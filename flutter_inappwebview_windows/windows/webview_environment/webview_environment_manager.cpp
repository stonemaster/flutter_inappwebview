#include <DispatcherQueue.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include "../in_app_webview/in_app_webview_settings.h"
#include "../proxy_manager.h"
#include "../utils/flutter.h"
#include "../utils/log.h"
#include "../utils/string.h"
#include "../utils/vector.h"
#include "webview_environment_manager.h"

namespace flutter_inappwebview_plugin
{
  WebViewEnvironmentManager::WebViewEnvironmentManager(const FlutterInappwebviewWindowsPlugin* plugin)
    : plugin(plugin),
    ChannelDelegate(plugin->registrar->messenger(), WebViewEnvironmentManager::METHOD_CHANNEL_NAME)
  {
    windowClass_.lpszClassName = WebViewEnvironmentManager::CLASS_NAME;
    windowClass_.lpfnWndProc = &DefWindowProc;

    RegisterClass(&windowClass_);

    hwnd_ = CreateWindowEx(0, windowClass_.lpszClassName, L"", 0, 0,
      0, 0, 0,
      plugin->registrar->GetView()->GetNativeWindow(),
      nullptr,
      windowClass_.hInstance, nullptr);
  }

  void WebViewEnvironmentManager::HandleMethodCall(const flutter::MethodCall<flutter::EncodableValue>& method_call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result)
  {
    auto* arguments = std::get_if<flutter::EncodableMap>(method_call.arguments());
    auto& methodName = method_call.method_name();

    if (string_equals(methodName, "create")) {
      auto id = get_fl_map_value<std::string>(*arguments, "id");
      auto settingsMap = get_optional_fl_map_value<flutter::EncodableMap>(*arguments, "settings");
      auto settings = settingsMap.has_value() ? std::make_unique<WebViewEnvironmentSettings>(settingsMap.value()) : nullptr;
      createWebViewEnvironment(id, std::move(settings), std::move(result));
    }
    else if (string_equals(methodName, "getAvailableVersion")) {
      auto browserExecutableFolder = get_optional_fl_map_value<std::string>(*arguments, "browserExecutableFolder");
      result->Success(make_fl_value(getAvailableVersion(browserExecutableFolder)));
    }
    else if (string_equals(methodName, "compareBrowserVersions")) {
      auto version1 = get_fl_map_value<std::string>(*arguments, "version1");
      auto version2 = get_fl_map_value<std::string>(*arguments, "version2");
      result->Success(make_fl_value(compareBrowserVersions(version1, version2)));
    }
    else {
      result->NotImplemented();
    }
  }

  void WebViewEnvironmentManager::createWebViewEnvironment(const std::string& id, std::unique_ptr<WebViewEnvironmentSettings> settings, std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result)
  {
    auto result_ = std::shared_ptr<flutter::MethodResult<flutter::EncodableValue>>(std::move(result));

    auto webViewEnvironment = std::make_unique<WebViewEnvironment>(plugin, id);
    webViewEnvironment->create(std::move(settings),
      [this, id, result_](HRESULT errorCode)
      {
        if (succeededOrLog(errorCode)) {
          result_->Success(true);
        }
        else {
          result_->Error("0", "Cannot create WebViewEnvironment: " + getHRMessage(errorCode));
          if (map_contains(webViewEnvironments, id)) {
            webViewEnvironments.erase(id);
          }
        }
      });
    webViewEnvironments.insert({ id, std::move(webViewEnvironment) });
  }

  std::string WebViewEnvironmentManager::currentProxyArgsSnapshot() const
  {
    if (!plugin || !plugin->proxyManager) {
      return "";
    }
    std::string snapshot;
    auto proxyServer = plugin->proxyManager->getProxyServerArg();
    if (proxyServer.has_value()) {
      snapshot += *proxyServer;
    }
    snapshot += "|";
    auto proxyBypass = plugin->proxyManager->getProxyBypassListArg();
    if (proxyBypass.has_value()) {
      snapshot += *proxyBypass;
    }
    return snapshot;
  }

  void WebViewEnvironmentManager::createOrGetDefaultWebViewEnvironment(const std::function<void(WebViewEnvironment*)> completionHandler)
  {
    auto currentProxyArgs = currentProxyArgsSnapshot();
    if (defaultEnvironmentCreationInProgress_) {
      // A default environment is already being created (concurrent webview
      // creations, e.g. all tabs resuming after the proxy rebuild). Park the
      // caller on that completion instead of racing another creation — and
      // never drop the in-flight environment: WebViewEnvironment::create
      // registers OS completion callbacks capturing `this`, so destroying
      // the object mid-flight is a use-after-free.
      if (completionHandler) {
        pendingDefaultEnvironmentCallbacks_.push_back(completionHandler);
      }
      return;
    }
    if (defaultEnvironment_) {
      if (defaultEnvironmentProxyArgs_ == currentProxyArgs) {
        if (completionHandler) {
          completionHandler(defaultEnvironment_.get());
        }
        return;
      }
      // Proxy args changed since the cached environment was created (e.g.
      // setProxyOverride for the VPN tunnel). The --proxy-server browser
      // argument is fixed for the lifetime of the WebView2 browser process,
      // so the cached environment can never pick the new args up: drop it
      // and let the environment created below (or by a later webview
      // creation) carry the new args. Note that creating an environment with
      // different args fails with HRESULT_FROM_WIN32(ERROR_INVALID_STATE)
      // (0x8007139F) while the old browser process is still running, so
      // callers must close their webviews first (see the app's Windows proxy
      // rebuild) and may need to retry. We deliberately fail closed instead
      // of serving the stale (unproxied) environment.
      // Safe to drop here: the args snapshot is only set once the creation
      // completed, so an in-flight environment never reaches this branch.
      debugLog("default WebViewEnvironment is stale (proxy args changed), recreating");
      defaultEnvironment_.reset();
      defaultEnvironmentProxyArgs_.reset();
    }

    defaultEnvironmentCreationInProgress_ = true;
    if (completionHandler) {
      pendingDefaultEnvironmentCallbacks_.push_back(completionHandler);
    }
    defaultEnvironment_ = std::make_unique<WebViewEnvironment>(plugin, "-1");
    defaultEnvironment_->create(nullptr, [this, currentProxyArgs](HRESULT errorCode)
      {
        defaultEnvironmentCreationInProgress_ = false;
        auto environment = SUCCEEDED(errorCode) ? defaultEnvironment_.get() : nullptr;
        if (SUCCEEDED(errorCode)) {
          defaultEnvironmentProxyArgs_ = currentProxyArgs;
        }
        else {
          failedAndLog(errorCode);
          defaultEnvironment_.reset();
          defaultEnvironmentProxyArgs_.reset();
        }
        auto callbacks = std::move(pendingDefaultEnvironmentCallbacks_);
        pendingDefaultEnvironmentCallbacks_.clear();
        for (const auto& callback : callbacks) {
          if (callback) {
            callback(environment);
          }
        }
      });
  }

  std::optional<std::string> WebViewEnvironmentManager::getAvailableVersion(std::optional<std::string> browserExecutableFolder)
  {
    wil::unique_cotaskmem_string versionInfo;
    if (succeededOrLog(GetAvailableCoreWebView2BrowserVersionString(browserExecutableFolder.has_value() ? utf8_to_wide(browserExecutableFolder.value()).c_str() : nullptr, &versionInfo))) {
      return wide_to_utf8(versionInfo.get());
    }
    return std::nullopt;
  }

  std::optional<int> WebViewEnvironmentManager::compareBrowserVersions(std::string version1, std::string version2)
  {
    int result = 0;
    if (succeededOrLog(CompareBrowserVersions(utf8_to_wide(version1).c_str(), utf8_to_wide(version2).c_str(), &result))) {
      return result;
    }
    return std::nullopt;
  }

  WebViewEnvironmentManager::~WebViewEnvironmentManager()
  {
    debugLog("dealloc WebViewEnvironmentManager");
    webViewEnvironments.clear();
    plugin = nullptr;
    defaultEnvironment_ = nullptr;
    if (hwnd_) {
      DestroyWindow(hwnd_);
    }
  }
}
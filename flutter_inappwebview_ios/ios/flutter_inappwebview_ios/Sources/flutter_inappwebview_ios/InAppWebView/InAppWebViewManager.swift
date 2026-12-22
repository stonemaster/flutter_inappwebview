//
//  InAppWebViewManager.swift
//  flutter_inappwebview
//
//  Created by Lorenzo Pichilli on 08/12/2019.
//

import Foundation
import WebKit
import Flutter

public class InAppWebViewManager: ChannelDelegate {
    static let METHOD_CHANNEL_NAME = "com.pichillilorenzo/flutter_inappwebview_manager"
    var plugin: InAppWebViewFlutterPlugin?
    var webViewForUserAgent: WKWebView?
    var defaultUserAgent: String?
    private var sharedGeneration = 0
    private var sharedDisposed = false
    private var sharedBusy = false
    private var sharedRequests: [(Int, [String], FlutterResult)] = []
    private var sharedLists: [WKContentRuleList] = []
    private let sharedControllers = NSHashTable<WKUserContentController>.weakObjects()
    
    var keepAliveWebViews: [String:FlutterWebViewController?] = [:]
    var windowWebViews: [Int64:WebViewTransport] = [:]
    var windowAutoincrementId: Int64 = 0
    
    init(plugin: InAppWebViewFlutterPlugin) {
        super.init(channel: FlutterMethodChannel(name: InAppWebViewManager.METHOD_CHANNEL_NAME, binaryMessenger: plugin.registrar.messenger()))
        self.plugin = plugin
    }
    
    public override func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let arguments = call.arguments as? NSDictionary
        
        switch call.method {
            case "setSharedContentBlockers":
                guard let paths = arguments?["paths"] as? [String], #available(iOS 11.0, *) else {
                    result(false)
                    return
                }
                sharedGeneration += 1
                sharedRequests.append((sharedGeneration, paths, result))
                processSharedRequests()
            case "getDefaultUserAgent":
                getDefaultUserAgent(completionHandler: { (value) in
                    result(value)
                })
                break
            case "handlesURLScheme":
                let urlScheme = arguments!["urlScheme"] as! String
                if #available(iOS 11.0, *) {
                    result(WKWebView.handlesURLScheme(urlScheme))
                } else {
                    result(false)
                }
                break
            case "disposeKeepAlive":
                let keepAliveId = arguments!["keepAliveId"] as! String
                disposeKeepAlive(keepAliveId: keepAliveId)
                result(true)
                break
            case "clearAllCache":
                let includeDiskFiles = arguments!["includeDiskFiles"] as! Bool
                clearAllCache(includeDiskFiles: includeDiskFiles, completionHandler: {
                    result(true)
                })
            case "setJavaScriptBridgeName":
                let bridgeName = arguments!["bridgeName"] as! String
                JavaScriptBridgeJS.set_JAVASCRIPT_BRIDGE_NAME(bridgeName: bridgeName)
                result(true)
                break
            case "getJavaScriptBridgeName":
                result(JavaScriptBridgeJS.get_JAVASCRIPT_BRIDGE_NAME())
                break
            default:
                result(FlutterMethodNotImplemented)
                break
        }
    }

    @available(iOS 11.0, *)
    func registerSharedContentController(_ controller: WKUserContentController) {
        guard !sharedDisposed else { return }
        if !sharedControllers.contains(controller) {
            sharedControllers.add(controller)
            sharedLists.forEach { controller.add($0) }
        }
    }

    @available(iOS 11.0, *)
    func isSharedContentController(_ controller: WKUserContentController) -> Bool {
        return sharedControllers.contains(controller)
    }

    @available(iOS 11.0, *)
    private func processSharedRequests() {
        guard !sharedBusy, !sharedRequests.isEmpty else { return }
        sharedBusy = true
        let (generation, paths, result) = sharedRequests.removeFirst()
        var finished = false
        func finish(_ success: Bool) {
            guard !finished else { return }
            finished = true
            result(success)
            self.sharedBusy = false
            self.processSharedRequests()
        }
        guard !sharedDisposed, generation == sharedGeneration else {
            finish(false)
            return
        }
        var identifiers: [String] = []
        for path in paths {
            let url = URL(fileURLWithPath: path)
            let name = url.lastPathComponent
            guard path.hasPrefix("/"), name.range(of: "^[0-9a-f]{64}\\.json$", options: .regularExpression) != nil else {
                finish(false)
                return
            }
            let identifier = "browser1-" + String(name.dropLast(5))
            guard !identifiers.contains(identifier) else {
                finish(false)
                return
            }
            identifiers.append(identifier)
        }
        guard let store = WKContentRuleListStore.default() else {
            finish(false)
            return
        }
        var lists: [WKContentRuleList] = []
        func compileNext(_ index: Int) {
            guard !self.sharedDisposed, generation == self.sharedGeneration else {
                finish(false)
                return
            }
            if index == paths.count {
                let oldLists = self.sharedLists
                for controller in self.sharedControllers.allObjects {
                    oldLists.forEach { controller.remove($0) }
                    lists.forEach { controller.add($0) }
                }
                self.sharedLists = lists
                store.getAvailableContentRuleListIdentifiers { available in
                    DispatchQueue.main.async {
                        let obsolete = (available ?? []).filter { $0.hasPrefix("browser1-") && !identifiers.contains($0) }
                        func prune(_ index: Int) {
                            guard index < obsolete.count, !self.sharedDisposed, generation == self.sharedGeneration else {
                                finish(true)
                                return
                            }
                            store.removeContentRuleList(forIdentifier: obsolete[index]) { _ in
                                DispatchQueue.main.async { prune(index + 1) }
                            }
                        }
                        prune(0)
                    }
                }
                return
            }
            store.lookUpContentRuleList(forIdentifier: identifiers[index]) { list, _ in
                DispatchQueue.main.async {
                    guard !self.sharedDisposed, generation == self.sharedGeneration else {
                        finish(false)
                        return
                    }
                    if let list = list {
                        lists.append(list)
                        compileNext(index + 1)
                        return
                    }
                    DispatchQueue.global(qos: .utility).async {
                        let json = try? String(contentsOfFile: paths[index], encoding: .utf8)
                        DispatchQueue.main.async {
                            guard !self.sharedDisposed, generation == self.sharedGeneration, let json = json else {
                                finish(false)
                                return
                            }
                            store.compileContentRuleList(forIdentifier: identifiers[index], encodedContentRuleList: json) { list, _ in
                                DispatchQueue.main.async {
                                    guard !self.sharedDisposed, generation == self.sharedGeneration, let list = list else {
                                        finish(false)
                                        return
                                    }
                                    lists.append(list)
                                    compileNext(index + 1)
                                }
                            }
                        }
                    }
                }
            }
        }
        compileNext(0)
    }
    
    public func getDefaultUserAgent(completionHandler: @escaping (_ value: String?) -> Void) {
        if defaultUserAgent == nil {
            webViewForUserAgent = WKWebView()
            webViewForUserAgent?.evaluateJavaScript("navigator.userAgent") { (value, error) in

                if error != nil {
                    print("Error occurred to get userAgent")
                    self.webViewForUserAgent = nil
                    completionHandler(nil)
                    return
                }

                if let unwrappedUserAgent = value as? String {
                    self.defaultUserAgent = unwrappedUserAgent
                    completionHandler(self.defaultUserAgent)
                } else {
                    print("Failed to get userAgent")
                }
                self.webViewForUserAgent = nil
            }
        } else {
            completionHandler(defaultUserAgent)
        }
    }
    
    public func disposeKeepAlive(keepAliveId: String) {
        if let flutterWebView = keepAliveWebViews[keepAliveId] as? FlutterWebViewController {
            flutterWebView.keepAliveId = nil
            flutterWebView.dispose(removeFromSuperview: true)
            keepAliveWebViews[keepAliveId] = nil
        }
    }
    
    public func clearAllCache(includeDiskFiles: Bool, completionHandler: @escaping () -> Void) {
        if #available(iOS 9.0, *) {
            var websiteDataTypes = Set([WKWebsiteDataTypeMemoryCache])
            if includeDiskFiles {
                websiteDataTypes.insert(WKWebsiteDataTypeDiskCache)
                if #available(iOS 11.3, *) {
                    websiteDataTypes.insert(WKWebsiteDataTypeFetchCache)
                }
                websiteDataTypes.insert(WKWebsiteDataTypeOfflineWebApplicationCache)
            }
            let date = NSDate(timeIntervalSince1970: 0)
            WKWebsiteDataStore.default().removeData(ofTypes: websiteDataTypes, modifiedSince: date as Date, completionHandler: completionHandler)
        } else {
            URLCache.shared.removeAllCachedResponses()
            completionHandler()
        }
    }
    
    public override func dispose() {
        sharedDisposed = true
        sharedGeneration += 1
        sharedLists.removeAll()
        sharedControllers.removeAllObjects()
        super.dispose()
        let keepAliveWebViewValues = keepAliveWebViews.values
        keepAliveWebViewValues.forEach {(keepAliveWebView: FlutterWebViewController?) in
            if let keepAliveId = keepAliveWebView?.keepAliveId {
                disposeKeepAlive(keepAliveId: keepAliveId)
            }
        }
        keepAliveWebViews.removeAll()
        windowWebViews.removeAll()
        webViewForUserAgent = nil
        defaultUserAgent = nil
        plugin = nil
    }
    
    deinit {
        dispose()
    }
}

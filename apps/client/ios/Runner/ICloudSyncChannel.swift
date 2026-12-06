import CloudKit
import Flutter
import Security
import UIKit

/// Native iOS / iPadOS CloudKit private-database + Synchronizable Keychain
/// bridge (`atermius/icloud_sync`).
///
/// Verifies embedded provisioning / Info.plist CloudKit entitlement metadata
/// before calling `CKContainer(identifier:)`, so simulator or unsigned builds
/// report `entitlement_missing` cleanly without raising an Objective-C
/// `CKException`.
final class ICloudSyncChannel {
  static let channelName = "atermius/icloud_sync"
  static let defaultContainerId = "iCloud.com.atermius.sync"
  static let defaultZoneName = "AtermiusVaultZone"
  static let recordType = "AtermiusEncryptedRecord"
  private static let inlineAssetThresholdBytes = 256 * 1024

  private let channel: FlutterMethodChannel
  private var observers: [NSObjectProtocol] = []

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: Self.channelName, binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
    let ubiquityObserver = NotificationCenter.default.addObserver(
      forName: .NSUbiquityIdentityDidChange,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.channel.invokeMethod("accountChanged", arguments: nil)
    }
    observers.append(ubiquityObserver)
    let ckObserver = NotificationCenter.default.addObserver(
      forName: .CKAccountChanged,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.channel.invokeMethod("accountChanged", arguments: nil)
    }
    observers.append(ckObserver)
  }

  deinit {
    for observer in observers {
      NotificationCenter.default.removeObserver(observer)
    }
  }

  // MARK: - Entitlement inspection

  private static func hasCloudKitEntitlement(for containerId: String) -> Bool {
    if let explicit = Bundle.main.object(forInfoDictionaryKey: "AtermiusICloudEntitled") as? Bool,
       explicit {
      return true
    }
    // Inspect embedded.mobileprovision on signed device / TestFlight builds;
    // App Store builds strip embedded.mobileprovision and set AtermiusICloudEntitled
    // (or have a receipt + container marker).
    if let provisionURL = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
       let raw = try? Data(contentsOf: provisionURL),
       let latin = String(data: raw, encoding: .isoLatin1),
       let plistStart = latin.range(of: "<?xml"),
       let plistEnd = latin.range(of: "</plist>") {
      let xmlSlice = String(latin[plistStart.lowerBound..<plistEnd.upperBound])
      if let xmlData = xmlSlice.data(using: .utf8),
         let plist = try? PropertyListSerialization.propertyList(from: xmlData, format: nil) as? [String: Any],
         let entitlements = plist["Entitlements"] as? [String: Any] {
        let services = (entitlements["com.apple.developer.icloud-services"] as? [String]) ?? []
        let containers = (entitlements["com.apple.developer.icloud-container-identifiers"] as? [String]) ?? []
        return (services.contains("CloudKit") || services.contains("CloudDocuments")) &&
          containers.contains(containerId)
      }
    }
    #if !targetEnvironment(simulator)
    if let receiptURL = Bundle.main.appStoreReceiptURL,
       FileManager.default.fileExists(atPath: receiptURL.path),
       let containers = Bundle.main.object(forInfoDictionaryKey: "AtermiusICloudContainers") as? [String] {
      return containers.contains(containerId)
    }
    #endif
    return false
  }

  // MARK: - Dispatch

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = (call.arguments as? [String: Any]) ?? [:]
    let containerId = (args["containerId"] as? String) ?? Self.defaultContainerId
    let zoneName = (args["zoneName"] as? String) ?? Self.defaultZoneName

    switch call.method {
    case "status":
      handleStatus(containerId: containerId, result: result)
    case "readMasterKey":
      let service = (args["service"] as? String) ?? "com.atermius.icloud-workspace-key.v1"
      let account = (args["account"] as? String) ?? "workspace-master-key"
      handleReadMasterKey(service: service, account: account, result: result)
    case "writeMasterKey":
      let service = (args["service"] as? String) ?? "com.atermius.icloud-workspace-key.v1"
      let account = (args["account"] as? String) ?? "workspace-master-key"
      guard let keyBase64 = args["keyBase64"] as? String,
            let keyData = Data(base64Encoded: keyBase64),
            keyData.count == 32 else {
        result(FlutterError(code: "invalid_key", message: "Expected 32-byte base64 key", details: nil))
        return
      }
      handleWriteMasterKey(service: service, account: account, keyData: keyData, result: result)
    case "ensureZone":
      handleEnsureZone(containerId: containerId, zoneName: zoneName, result: result)
    case "fetchChanges":
      let tokenBase64 = args["serverChangeTokenBase64"] as? String
      handleFetchChanges(
        containerId: containerId,
        zoneName: zoneName,
        tokenBase64: tokenBase64,
        result: result
      )
    case "pushChanges":
      let upserts = (args["upserts"] as? [[String: Any]]) ?? []
      let deleteNames = (args["deleteRecordNames"] as? [String]) ?? []
      handlePushChanges(
        containerId: containerId,
        zoneName: zoneName,
        upserts: upserts,
        deleteRecordNames: deleteNames,
        result: result
      )
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - Status

  private func handleStatus(containerId: String, result: @escaping FlutterResult) {
    let ubiquityPresent = FileManager.default.ubiquityIdentityToken != nil
    guard Self.hasCloudKitEntitlement(for: containerId) else {
      result([
        "status": "entitlement_missing",
        "containerId": containerId,
        "ubiquityPresent": ubiquityPresent,
      ])
      return
    }
    CKContainer(identifier: containerId).accountStatus { status, error in
      DispatchQueue.main.async {
        if let error = error {
          result([
            "status": "temporarily_unavailable",
            "containerId": containerId,
            "ubiquityPresent": ubiquityPresent,
            "error": error.localizedDescription,
          ])
          return
        }
        let mapped: String
        switch status {
        case .available:
          mapped = "available"
        case .noAccount:
          mapped = "no_account"
        case .restricted:
          mapped = "restricted"
        case .temporarilyUnavailable:
          mapped = "temporarily_unavailable"
        case .couldNotDetermine:
          mapped = "unknown"
        @unknown default:
          mapped = "unknown"
        }
        result([
          "status": mapped,
          "containerId": containerId,
          "ubiquityPresent": ubiquityPresent,
        ])
      }
    }
  }

  // MARK: - Synchronizable iCloud Keychain + local fallback

  private func handleReadMasterKey(
    service: String,
    account: String,
    result: @escaping FlutterResult
  ) {
    let syncQuery: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecAttrSynchronizable as String: kCFBooleanTrue!,
      kSecReturnData as String: kCFBooleanTrue!,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var syncItem: CFTypeRef?
    let syncStatus = SecItemCopyMatching(syncQuery as CFDictionary, &syncItem)
    if syncStatus == errSecSuccess, let data = syncItem as? Data, data.count == 32 {
      result([
        "keyBase64": data.base64EncodedString(),
        "syncedKeychain": true,
      ])
      return
    }

    let localQuery: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecAttrSynchronizable as String: kCFBooleanFalse!,
      kSecReturnData as String: kCFBooleanTrue!,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var localItem: CFTypeRef?
    let localStatus = SecItemCopyMatching(localQuery as CFDictionary, &localItem)
    if localStatus == errSecSuccess, let data = localItem as? Data, data.count == 32 {
      result([
        "keyBase64": data.base64EncodedString(),
        "syncedKeychain": false,
      ])
      return
    }
    result(nil)
  }

  private func handleWriteMasterKey(
    service: String,
    account: String,
    keyData: Data,
    result: @escaping FlutterResult
  ) {
    let syncLookup: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecAttrSynchronizable as String: kCFBooleanTrue!,
    ]
    SecItemDelete(syncLookup as CFDictionary)
    var syncAdd = syncLookup
    syncAdd[kSecValueData as String] = keyData
    syncAdd[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
    let syncStatus = SecItemAdd(syncAdd as CFDictionary, nil)
    if syncStatus == errSecSuccess {
      result(["syncedKeychain": true])
      return
    }

    let localLookup: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecAttrSynchronizable as String: kCFBooleanFalse!,
    ]
    SecItemDelete(localLookup as CFDictionary)
    var localAdd = localLookup
    localAdd[kSecValueData as String] = keyData
    localAdd[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    let localStatus = SecItemAdd(localAdd as CFDictionary, nil)
    if localStatus == errSecSuccess {
      result(["syncedKeychain": false])
    } else {
      result(FlutterError(
        code: "keychain_write_failed",
        message: "Keychain write failed (\(localStatus))",
        details: localStatus
      ))
    }
  }

  // MARK: - CloudKit Zone & Subscription

  private func handleEnsureZone(
    containerId: String,
    zoneName: String,
    result: @escaping FlutterResult
  ) {
    guard Self.hasCloudKitEntitlement(for: containerId) else {
      result(FlutterError(code: "entitlement_missing", message: "CloudKit entitlement missing", details: nil))
      return
    }
    let db = CKContainer(identifier: containerId).privateCloudDatabase
    let zoneID = CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName)
    let zone = CKRecordZone(zoneID: zoneID)
    let op = CKModifyRecordZonesOperation(recordZonesToSave: [zone], recordZoneIDsToDelete: nil)
    op.qualityOfService = .userInitiated
    op.modifyRecordZonesResultBlock = { outcome in
      switch outcome {
      case .success:
        let sub = CKRecordZoneSubscription(
          zoneID: zoneID,
          subscriptionID: "atermius-vault-zone-changes"
        )
        let info = CKSubscription.NotificationInfo()
        info.shouldSendContentAvailable = true
        sub.notificationInfo = info
        let subOp = CKModifySubscriptionsOperation(subscriptionsToSave: [sub], subscriptionIDsToDelete: nil)
        subOp.qualityOfService = .utility
        db.add(subOp)
        DispatchQueue.main.async {
          result(["ok": true])
        }
      case .failure(let error):
        DispatchQueue.main.async {
          result(FlutterError(
            code: Self.ckErrorCode(error),
            message: error.localizedDescription,
            details: nil
          ))
        }
      }
    }
    db.add(op)
  }

  // MARK: - Incremental Pull

  private func handleFetchChanges(
    containerId: String,
    zoneName: String,
    tokenBase64: String?,
    result: @escaping FlutterResult
  ) {
    guard Self.hasCloudKitEntitlement(for: containerId) else {
      result(FlutterError(code: "entitlement_missing", message: "CloudKit entitlement missing", details: nil))
      return
    }
    let db = CKContainer(identifier: containerId).privateCloudDatabase
    let zoneID = CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName)
    var previousToken: CKServerChangeToken?
    if let raw = tokenBase64, !raw.isEmpty, let data = Data(base64Encoded: raw) {
      previousToken = try? NSKeyedUnarchiver.unarchivedObject(
        ofClass: CKServerChangeToken.self,
        from: data
      )
    }

    let config = CKFetchRecordZoneChangesOperation.ZoneConfiguration(
      previousServerChangeToken: previousToken
    )
    let op = CKFetchRecordZoneChangesOperation(
      recordZoneIDs: [zoneID],
      configurationsByRecordZoneID: [zoneID: config]
    )
    op.fetchAllChanges = true
    op.qualityOfService = .userInitiated

    let lock = NSLock()
    var changedRecords: [[String: Any]] = []
    var deletedNames: [String] = []
    var updatedToken: CKServerChangeToken?
    var tokenExpired = false
    var zoneNotFound = false

    op.recordWasChangedBlock = { _, recordResult in
      if case .success(let record) = recordResult,
         let dict = Self.serializeRecord(record) {
        lock.lock()
        changedRecords.append(dict)
        lock.unlock()
      }
    }
    op.recordWithIDWasDeletedBlock = { recordID, _ in
      lock.lock()
      deletedNames.append(recordID.recordName)
      lock.unlock()
    }
    op.recordZoneFetchResultBlock = { _, zoneResult in
      lock.lock()
      defer { lock.unlock() }
      switch zoneResult {
      case .success(let (serverChangeToken, _, _)):
        updatedToken = serverChangeToken
      case .failure(let error):
        if let ckErr = error as? CKError {
          if ckErr.code == .changeTokenExpired {
            tokenExpired = true
          } else if ckErr.code == .zoneNotFound || ckErr.code == .userDeletedZone {
            zoneNotFound = true
          }
        }
      }
    }
    op.fetchRecordZoneChangesResultBlock = { opResult in
      DispatchQueue.main.async {
        if tokenExpired {
          result([
            "records": [],
            "deletedRecordNames": [],
            "tokenExpired": true,
            "zoneNotFound": false,
          ])
          return
        }
        if zoneNotFound {
          result([
            "records": [],
            "deletedRecordNames": [],
            "tokenExpired": false,
            "zoneNotFound": true,
          ])
          return
        }
        switch opResult {
        case .success:
          var nextTokenBase64: String?
          if let token = updatedToken,
             let data = try? NSKeyedArchiver.archivedData(
               withRootObject: token,
               requiringSecureCoding: true
             ) {
            nextTokenBase64 = data.base64EncodedString()
          }
          result([
            "records": changedRecords,
            "deletedRecordNames": deletedNames,
            "serverChangeTokenBase64": nextTokenBase64 as Any,
            "tokenExpired": false,
            "zoneNotFound": false,
          ])
        case .failure(let error):
          if let ckErr = error as? CKError, ckErr.code == .changeTokenExpired {
            result([
              "records": [],
              "deletedRecordNames": [],
              "tokenExpired": true,
              "zoneNotFound": false,
            ])
            return
          }
          if let ckErr = error as? CKError,
             ckErr.code == .zoneNotFound || ckErr.code == .userDeletedZone {
            result([
              "records": [],
              "deletedRecordNames": [],
              "tokenExpired": false,
              "zoneNotFound": true,
            ])
            return
          }
          result(FlutterError(
            code: Self.ckErrorCode(error),
            message: error.localizedDescription,
            details: nil
          ))
        }
      }
    }
    db.add(op)
  }

  // MARK: - Batch Push

  private func handlePushChanges(
    containerId: String,
    zoneName: String,
    upserts: [[String: Any]],
    deleteRecordNames: [String],
    result: @escaping FlutterResult
  ) {
    guard Self.hasCloudKitEntitlement(for: containerId) else {
      result(FlutterError(code: "entitlement_missing", message: "CloudKit entitlement missing", details: nil))
      return
    }
    let db = CKContainer(identifier: containerId).privateCloudDatabase
    let zoneID = CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName)

    var tempFiles: [URL] = []
    var recordsToSave: [CKRecord] = []
    recordsToSave.reserveCapacity(upserts.count)

    for item in upserts {
      guard let recordName = item["recordName"] as? String,
            let entityKind = item["entityKind"] as? String,
            let entityId = item["entityId"] as? String,
            let revisionId = item["revisionId"] as? String,
            let updatedAtMs = item["updatedAtMs"] as? NSNumber,
            let isDeleted = item["isDeleted"] as? Bool,
            let keyId = item["keyId"] as? String,
            let ciphertextBase64 = item["ciphertextBase64"] as? String,
            let ciphertext = Data(base64Encoded: ciphertextBase64) else {
        continue
      }
      let recordID = CKRecord.ID(recordName: recordName, zoneID: zoneID)
      let record = CKRecord(recordType: Self.recordType, recordID: recordID)
      record["entityKind"] = entityKind as CKRecordValue
      record["entityId"] = entityId as CKRecordValue
      record["revisionId"] = revisionId as CKRecordValue
      record["updatedAtMs"] = updatedAtMs.int64Value as CKRecordValue
      record["isDeleted"] = (isDeleted ? 1 : 0) as CKRecordValue
      record["keyId"] = keyId as CKRecordValue
      if ciphertext.count > Self.inlineAssetThresholdBytes {
        let tmp = FileManager.default.temporaryDirectory
          .appendingPathComponent("atermius-ck-\(UUID().uuidString).bin")
        do {
          try ciphertext.write(to: tmp, options: .atomic)
          tempFiles.append(tmp)
          record["ciphertextAsset"] = CKAsset(fileURL: tmp)
          record["ciphertext"] = nil
        } catch {
          continue
        }
      } else {
        record["ciphertext"] = ciphertext as CKRecordValue
        record["ciphertextAsset"] = nil
      }
      recordsToSave.append(record)
    }

    let idsToDelete = deleteRecordNames.map { CKRecord.ID(recordName: $0, zoneID: zoneID) }
    if recordsToSave.isEmpty && idsToDelete.isEmpty {
      result(["savedCount": 0, "deletedCount": 0])
      return
    }

    let op = CKModifyRecordsOperation(recordsToSave: recordsToSave, recordIDsToDelete: idsToDelete)
    op.savePolicy = .allKeys
    op.isAtomic = false
    op.qualityOfService = .userInitiated
    op.modifyRecordsResultBlock = { outcome in
      for tmp in tempFiles {
        try? FileManager.default.removeItem(at: tmp)
      }
      DispatchQueue.main.async {
        switch outcome {
        case .success:
          result([
            "savedCount": recordsToSave.count,
            "deletedCount": idsToDelete.count,
          ])
        case .failure(let error):
          result(FlutterError(
            code: Self.ckErrorCode(error),
            message: error.localizedDescription,
            details: nil
          ))
        }
      }
    }
    db.add(op)
  }

  private static func serializeRecord(_ record: CKRecord) -> [String: Any]? {
    guard record.recordType == Self.recordType,
          let entityKind = record["entityKind"] as? String,
          let entityId = record["entityId"] as? String,
          let revisionId = record["revisionId"] as? String,
          let updatedAtNumber = record["updatedAtMs"] as? NSNumber,
          let keyId = record["keyId"] as? String else {
      return nil
    }
    let isDeleted = ((record["isDeleted"] as? NSNumber)?.intValue ?? 0) != 0
    var ciphertextData = record["ciphertext"] as? Data
    if ciphertextData == nil,
       let asset = record["ciphertextAsset"] as? CKAsset,
       let url = asset.fileURL {
      ciphertextData = try? Data(contentsOf: url)
    }
    guard let payload = ciphertextData else {
      return nil
    }
    return [
      "recordName": record.recordID.recordName,
      "entityKind": entityKind,
      "entityId": entityId,
      "revisionId": revisionId,
      "updatedAtMs": updatedAtNumber.int64Value,
      "isDeleted": isDeleted,
      "keyId": keyId,
      "ciphertextBase64": payload.base64EncodedString(),
    ]
  }

  private static func ckErrorCode(_ error: Error) -> String {
    guard let ckErr = error as? CKError else {
      return "cloudkit_error"
    }
    switch ckErr.code {
    case .notAuthenticated:
      return "no_account"
    case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited:
      return "temporarily_unavailable"
    case .quotaExceeded:
      return "quota_exceeded"
    case .zoneNotFound, .userDeletedZone:
      return "zone_not_found"
    case .changeTokenExpired:
      return "token_expired"
    default:
      return "cloudkit_\(ckErr.code.rawValue)"
    }
  }
}

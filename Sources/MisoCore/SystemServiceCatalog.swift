enum SystemServiceCatalog {
  private static let siriServices = [
    "com.apple.siriappintentsd", "com.apple.assistant_service", "com.apple.assistantd",
    "com.apple.SiriTTSTrainingAgent", "com.apple.sirittsd",
    "com.apple.siriinferenced", "com.apple.siriknowledged", "com.apple.assistant_cdmd",
    "com.apple.parsecd", "com.apple.parsec-fbf", "com.apple.siriactionsd",
  ]

  private static let existingFeatures: [String: [String]] = [
    "advertising": [
      "com.apple.ap.adprivacyd", "com.apple.ap.promotedcontentd", "com.apple.tipsd",
      "com.apple.ndoagent", "com.apple.amsengagementd",
    ],
    "siri": siriServices,
    "appleIntelligence": [
      "com.apple.generativeexperiencesd", "com.apple.privatecloudcomputed",
      "com.apple.modelcatalogd", "com.apple.ModelCatalogAgent", "com.apple.modelmanagerd",
      "com.apple.visualintelligenced", "com.apple.GenerativeFunctions.agentstored",
      "com.apple.contextstored", "com.apple.intelligencecontextd",
      "com.apple.intelligenceplatformd", "com.apple.intelligenceflowd",
      "com.apple.intelligencetasksd", "com.apple.callintelligenced",
    ],
    "telemetryUpload": [
      "com.apple.SubmitDiagInfo", "com.apple.diagnosticspushd",
      "com.apple.geoanalyticsd",
      "com.apple.wifianalyticsd",
    ],
    "photoAnalysis": ["com.apple.photoanalysisd", "com.apple.mediaanalysisd"],
    "cloudSync": [
      "com.apple.cloudd", "com.apple.bird", "com.apple.cloudphotod", "com.apple.icloudwebd",
      "com.apple.icloudmailagent", "com.apple.cloudsettingssyncagent", "com.apple.syncdefaultsd",
      "com.apple.iCloudNotificationAgent", "com.apple.iCloudUserNotificationsd",
      "com.apple.SafariBookmarksSyncAgent", "com.apple.AOSPushRelay",
      "com.apple.security.keychain-circle-notification",
    ],
    "messages": [
      "com.apple.imagent", "com.apple.imautomatichistorydeletionagent",
      "com.apple.imcore.imtransferagent", "com.apple.telephonyutilities.callservicesd",
      "com.apple.callhistoryd", "com.apple.CallHistoryPluginHelper",
      "com.apple.CallHistorySyncHelper", "com.apple.businessservicesd",
      "com.apple.facetimemessagestored", "com.apple.CommCenter",
    ],
    "continuity": [
      "com.apple.sharingd", "com.apple.rapportd", "com.apple.nearbyd",
      "com.apple.AirPlayXPCHelper", "com.apple.mediacontinuityd", "com.apple.replicatord",
      "com.apple.sidecar-relay", "com.apple.sidecar-display-agent",
      "com.apple.cmio.ContinuityCaptureAgent", "com.apple.companiond",
    ],
    "home": [
      "com.apple.homed", "com.apple.homeeventsd", "com.apple.threadradiod",
      "com.apple.ThreadCommissionerService", "com.apple.homeenergyd",
    ],
    "personalApps": [
      "com.apple.newsd", "com.apple.weatherd", "com.apple.familycircled",
      "com.apple.contactsd", "com.apple.calaccessd", "com.apple.remindd",
      "com.apple.dataaccess.dataaccessd", "com.apple.email.maild",
      "com.apple.contacts.postersyncd", "com.apple.contacts.donation-agent",
      "com.apple.AddressBook.AssistantService", "com.apple.AddressBook.SourceSync",
      "com.apple.AddressBook.abd", "com.apple.peopled", "com.apple.notes.exchangenotesd",
      "com.apple.itunescloudd", "com.apple.musicd", "com.apple.amp.mediasharingd",
      "com.apple.mediastream.mstreamd", "com.apple.shazamd", "com.apple.bookassetd",
      "com.apple.bookdatastored", "com.apple.AMPArtworkAgent", "com.apple.AMPDeviceDiscoveryAgent",
      "com.apple.AMPDevicesAgent", "com.apple.AMPLibraryAgent", "com.apple.AMPSystemPlayerAgent",
      "com.apple.videosubscriptionsd", "com.apple.watchlistd", "com.apple.gamed",
      "com.apple.sociallayerd", "com.apple.studentd",
    ],
  ]

  private static let cloudFeatures: [String: [String]] = [
    "bluetooth": [
      "com.apple.BlueTool", "com.apple.bluetoothd", "com.apple.BluetoothUIService",
      "com.apple.bluetoothUIServer", "com.apple.bluetoothaudiod", "com.apple.bluetoothuserd",
    ],
    "wifi": [
      "com.apple.airportd", "com.apple.wifiFirmwareLoader", "com.apple.wifip2pd",
      "com.apple.wifivelocityd", "com.apple.AirPortBaseStationAgent", "com.apple.wifi.WiFiAgent",
    ],
    "desktopWidgets": ["com.apple.chronod"],
    "spotlightUI": ["com.apple.Spotlight"],
  ]

  static let features = existingFeatures.merging(cloudFeatures) { _, new in new }

  static var rules: [String: [SystemServiceRules.Rule]] {
    var result = existingFeatures.mapValues { labels in
      [15, 26, 27].map { major in
        SystemServiceRules.Rule(scope: .major(major), action: .services(labels))
      }
    }
    let controlIntentBuilds = ImageProfile.all.compactMap { profile -> SystemServiceRules.Scope? in
      guard profile.keepSiriControlIntents,
        let version = try? MacOSVersion(profile.restore.release.version)
      else { return nil }
      return .build(version.major, version.minor, version.patch, profile.restore.release.build)
    }
    let siriWithoutControlIntents = siriServices.filter { $0 != "com.apple.siriactionsd" }
    result["siri", default: []] += controlIntentBuilds.map {
      SystemServiceRules.Rule(scope: $0, action: .services(siriWithoutControlIntents))
    }
    for (feature, labels) in cloudFeatures {
      result[feature] = [
        SystemServiceRules.Rule(
          scope: .build(26, 7, 3, "25G342"),
          action: feature == "bluetooth"
            ? .skip("Bluetooth audio dependencies must remain available to CoreAudio")
            : .services(labels, requirePresence: true))
      ]
    }
    return result
  }
}

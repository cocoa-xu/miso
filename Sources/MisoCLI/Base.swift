import ArgumentParser
import Foundation
import MisoCore

struct Base: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Prepare target-compatible Base inputs without starting a VM.",
    subcommands: [
      Defaults.self, Prepare.self, Resolve.self, Archive.self, Static.self, Bootstrap.self,
      Bottles.self,
      Ruby.self, Packages.self, Taps.self, GCM.self, Runner.self, Security.self, Settings.self,
      CA.self, PrepareParent.self, PreparePolicy.self,
      Cleanup.self, SettingsGuest.self, CleanupGuest.self, CleanupGuestPlan.self, Recipe.self, Build.self,
    ])

  struct PrepareParent: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Recover Base boot inputs from an unbooted Vanilla parent without an IPSW or VM.")
    @Option var source: String
    @Option var output: String

    @MainActor func run() async throws {
      let cancellation = try CancellationScope()
      defer { withExtendedLifetime(cancellation) {} }
      try printJSON(
        BaseParentInputs.run(
          source: fileURL(source), output: fileURL(output), cancellation: cancellation.token))
    }
  }

  struct PreparePolicy: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Bind reviewed Base policy templates to an unbooted Vanilla image.")
    @Option var source: String
    @Option var security: String
    @Option var settings: String
    @Option var output: String

    @MainActor func run() async throws {
      let cancellation = try CancellationScope()
      defer { withExtendedLifetime(cancellation) {} }
      try printJSON(
        BasePolicyPreparation.run(
          source: fileURL(source), security: fileURL(security), settings: fileURL(settings),
          output: fileURL(output), cancellation: cancellation.token))
    }
  }


  struct SoftwareLayerOptions: ParsableArguments {
    @Option(help: "Use a qualified Tahoe bottle layer from this directory.") var softwareLayer: String?
    @Option(help: "SHA-256 of the authorized layer-manifest.json.") var softwareLayerSha256: String?

    func request(recipe: URL?) throws -> BottleSoftwareLayer? {
      try BottleSoftwareLayer.optional(directory: softwareLayer.map(fileURL), sha256: softwareLayerSha256, recipe: recipe)
    }
  }

  struct Build: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Build an offline Base bundle from verified replay inputs.")
    @Option var source: String
    @Option var recipe: String
    @Option var inputs: String
    @Option var output: String
    @OptionGroup var layer: SoftwareLayerOptions
    @Flag var keepIntermediates = false
    @Flag(help: "Finish after the verified, stopped Homebrew bootstrap stage.") var throughBootstrap = false
    @Option(help: "Use the 02 bundle and stage receipts from a completed --through-bootstrap build.")
    var preparedBootstrap: String?
    @Option(help: "Host-recorded SHA-256 of the prepared bootstrap journal.") var bootstrapJournalSha256: String?
    @Option(help: "Reuse stages 01–07 from a stopped Base build with the same recipe.")
    var preparedSoftware: String?
    @Option(help: "Host-recorded SHA-256 of the completed 07-gcm journal.")
    var softwareJournalSha256: String?
    @MainActor func run() async throws {
      let cancellation = try CancellationScope()
      defer { withExtendedLifetime(cancellation) {} }
      try printJSON(
        BasePipeline.run(
          source: fileURL(source), recipe: fileURL(recipe), inputs: fileURL(inputs),
          output: fileURL(output), keepIntermediates: keepIntermediates,
          throughBootstrap: throughBootstrap, preparedBootstrap: preparedBootstrap.map(fileURL),
          bootstrapJournalSHA256: bootstrapJournalSha256,
          softwareLayer: try layer.request(recipe: fileURL(recipe)),
          preparedSoftware: preparedSoftware.map(fileURL), softwareJournalSHA256: softwareJournalSha256,
          cancellation: cancellation.token))
    }
  }

  struct Prepare: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Resolve and archive Base software inputs without root or a VM.")
    @Option var targetVersion: String
    @Option var targetBuild: String
    @Option var config: String?
    @Option var sources: String?
    @Option var bundlerVersion: String?
    @Option var jobs: Int = 4
    @Option var output: String
    @Option(help: "Replay a complete preparation directory without any network requests.")
    var cache: String?
    @Option(help: "Import an existing formula resolution together with --resolved-bottles.")
    var resolvedFormulae: String?
    @Option var resolvedBottles: String?

    func run() async throws {
      let cancellation = try CancellationScope()
      defer { withExtendedLifetime(cancellation) {} }
      let settings =
        try config.map { try JSON.read(BaseConfiguration.self, from: fileURL($0)) }
        ?? BaseConfiguration()
      let repositories =
        try sources.map {
          try JSON.read(BaseSourceConfiguration.self, from: fileURL($0))
        } ?? BaseSourceConfiguration()
      try printJSON(
        await BaseSoftwarePreparation.run(
          target: .init(version: targetVersion, build: targetBuild), configuration: settings,
          sources: repositories, bundlerVersion: bundlerVersion, jobs: jobs,
          output: fileURL(output),
          cache: cache.map(fileURL), resolvedFormulae: resolvedFormulae.map(fileURL),
          resolvedBottles: resolvedBottles.map(fileURL), cancellation: cancellation.token))
    }
  }

  struct Recipe: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Bind prepared software to an existing target-specific Base recipe.")
    @Option var software: String
    @Option var template: String
    @Option var inputs: String
    @Option var output: String

    @MainActor func run() async throws {
      let cancellation = try CancellationScope()
      defer { withExtendedLifetime(cancellation) {} }
      try printJSON(
        BaseRecipeAssembly.run(
          software: fileURL(software), template: fileURL(template), inputs: fileURL(inputs),
          output: fileURL(output), cancellation: cancellation.token))
    }
  }

  struct Cleanup: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Remove build caches and audit offline Base functionality.")
    @Option var source: String
    @Option var plan: String
    @Option var output: String
    @Option var username = "admin"
    func run() throws {
      let cancellation = try CancellationScope()
      defer { withExtendedLifetime(cancellation) {} }
      try printJSON(
        BaseCleanup.run(
          source: fileURL(source), plan: fileURL(plan), output: fileURL(output),
          username: username, cancellation: cancellation.token))
    }
  }

  struct GuestStageOptions: ParsableArguments {
    @Option var plan: String
    @Option var planSha256: String
    @Option var output: String
    @Option var username = "admin"
  }

  struct SettingsGuest: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Configure Tart supervision and Spotlight in a booted virtual Mac.")
    @OptionGroup var stage: GuestStageOptions
    func run() throws {
      let cancellation = try CancellationScope()
      defer { withExtendedLifetime(cancellation) {} }
      try printJSON(BaseGuestSettings.run(
        plan: fileURL(stage.plan), planSHA256: stage.planSha256,
        output: fileURL(stage.output), username: stage.username, cancellation: cancellation.token))
    }
  }

  struct CleanupGuest: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Remove Base build caches and verify installed development tools in a booted virtual Mac.")
    @OptionGroup var stage: GuestStageOptions
    func run() throws {
      let cancellation = try CancellationScope()
      defer { withExtendedLifetime(cancellation) {} }
      try printJSON(BaseGuestCleanup.run(
        plan: fileURL(stage.plan), planSHA256: stage.planSha256,
        output: fileURL(stage.output), username: stage.username, cancellation: cancellation.token))
    }
  }

  struct CleanupGuestPlan: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Derive a cleanup plan from a Base recipe and a completed guest certificate journal.")
    @Option var recipe: String
    @Option var inputs: String
    @Option var certificateJournal: String
    @Option var certificateJournalSha256: String
    @Option var output: String
    func run() throws {
      let cancellation = try CancellationScope()
      defer { withExtendedLifetime(cancellation) {} }
      try printJSON(BaseGuestCleanup.plan(
        recipe: fileURL(recipe), inputs: fileURL(inputs), certificateJournal: fileURL(certificateJournal),
        certificateJournalSHA256: certificateJournalSha256, output: fileURL(output), cancellation: cancellation.token))
    }
  }

  struct CA: ParsableCommand {
    static let configuration = CommandConfiguration(
      commandName: "ca", abstract: "Verify or install target-derived certificate bundles.",
      subcommands: [Verify.self, Install.self, InstallGuest.self])
    struct Inputs: ParsableArguments {
      @Option var plan: String
      @Option var inputs: String
    }
    struct Verify: ParsableCommand {
      @OptionGroup var inputs: Inputs
      func run() throws {
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(
          BaseCAInputs.verify(
            plan: fileURL(inputs.plan), inputs: fileURL(inputs.inputs),
            cancellation: cancellation.token))
      }
    }
    struct Install: ParsableCommand {
      @OptionGroup var inputs: Inputs
      @Option var source: String
      @Option var output: String
      @Option var username = "admin"
      func run() throws {
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(
          BaseCertificates.run(
            source: fileURL(source), plan: fileURL(inputs.plan), inputs: fileURL(inputs.inputs),
            output: fileURL(output), username: username, cancellation: cancellation.token))
      }
    }

    struct InstallGuest: ParsableCommand {
      static let configuration = CommandConfiguration(
        abstract: "Install the pinned certificate bundle in a booted virtual Mac.")
      @OptionGroup var inputs: Inputs
      @Option var planSha256: String
      @Option var output: String
      @Option var username = "admin"

      func run() throws {
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(
          BaseGuestCertificates.install(
            plan: fileURL(inputs.plan), planSHA256: planSha256, inputs: fileURL(inputs.inputs),
            output: fileURL(output), username: username, cancellation: cancellation.token))
      }
    }
  }

  struct Settings: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Install offline guest-agent and Spotlight settings.")
    @Option var source: String
    @Option var plan: String
    @Option var output: String
    func run() throws {
      let cancellation = try CancellationScope()
      defer { withExtendedLifetime(cancellation) {} }
      try printJSON(
        BaseSystemSettings.run(
          source: fileURL(source), plan: fileURL(plan),
          output: fileURL(output), cancellation: cancellation.token))
    }
  }

  struct Security: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Apply explicit offline Base security and automation settings.")
    @Option var source: String
    @Option var plan: String
    @Option var boot: String
    @Option var material: String
    @Option var output: String
    @Option var username = "admin"
    @MainActor func run() async throws {
      let cancellation = try CancellationScope()
      defer { withExtendedLifetime(cancellation) {} }
      if let stock = try BaseStockSecurity.readPlan(fileURL(plan)) {
        try printJSON(
          BaseStockSecurity.run(
            source: fileURL(source), plan: stock, boot: fileURL(boot), output: fileURL(output),
            username: username, cancellation: cancellation.token))
        return
      }
      try printJSON(
        BaseSecurity.run(
          source: fileURL(source), plan: fileURL(plan), boot: fileURL(boot),
          material: fileURL(material), output: fileURL(output), username: username,
          cancellation: cancellation.token))
    }
  }

  struct GCM: ParsableCommand {
    static let configuration = CommandConfiguration(
      commandName: "gcm",
      abstract: "Install a verified credential manager package and offline Git configuration.",
      subcommands: [Resolve.self, Verify.self, Inspect.self, Install.self, InstallGuest.self])

    struct Resolve: AsyncParsableCommand {
      static let configuration = CommandConfiguration(
        abstract: "Resolve the target-compatible credential manager cask snapshot.")
      @Option var targetVersion: String
      @Option var targetBuild: String
      @Option var packageVersion: String?
      @Option var output: String
      @Option var cache: String?

      func run() async throws {
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(
          await BaseGCMResolution.run(
            target: .init(version: targetVersion, build: targetBuild), version: packageVersion,
            output: fileURL(output), cache: cache.map(fileURL), cancellation: cancellation.token))
      }
    }

    struct Inputs: ParsableArguments {
      @Option var plan: String
      @Option var inputs: String
    }

    struct Verify: ParsableCommand {
      @OptionGroup var inputs: Inputs
      func run() throws {
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(
          BaseGCMInputs.verify(
            plan: fileURL(inputs.plan), inputs: fileURL(inputs.inputs),
            cancellation: cancellation.token))
      }
    }

    struct Inspect: ParsableCommand {
      @OptionGroup var inputs: Inputs
      @Option var output: String
      func run() throws {
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(
          BaseGCMInputs.inspect(
            plan: fileURL(inputs.plan), inputs: fileURL(inputs.inputs),
            output: fileURL(output), cancellation: cancellation.token))
      }
    }

    struct Install: ParsableCommand {
      @OptionGroup var inputs: Inputs
      @Option var source: String
      @Option var output: String
      @Option var username = "admin"
      func run() throws {
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(
          BaseGCM.run(
            source: fileURL(source), plan: fileURL(inputs.plan),
            inputs: fileURL(inputs.inputs), output: fileURL(output), username: username,
            cancellation: cancellation.token))
      }
    }

    struct InstallGuest: ParsableCommand {
      static let configuration = CommandConfiguration(
        abstract: "Install the verified GCM payload in a booted guest without running installer scripts.")
      @OptionGroup var inputs: Inputs
      @Option var planSha256: String
      @Option var output: String
      @Option var username = "admin"

      func run() throws {
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(
          BaseGuestGCM.install(
            plan: fileURL(inputs.plan), planSHA256: planSha256, inputs: fileURL(inputs.inputs),
            output: fileURL(output), username: username, cancellation: cancellation.token))
      }
    }
  }

  struct Taps: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Resolve, validate or install Homebrew tap inputs.",
      subcommands: [Resolve.self, Verify.self, Install.self])

    struct Resolve: AsyncParsableCommand {
      @Option var targetVersion: String
      @Option var targetBuild: String
      @Option var config: String?
      @Option var sources: String?
      @Option var cache: String?
      @Option var output: String

      func run() async throws {
        let settings =
          try config.map { try JSON.read(BaseConfiguration.self, from: fileURL($0)) }
          ?? BaseConfiguration()
        try settings.validate()
        let mirrors =
          try sources.map { try JSON.read(BaseSourceConfiguration.self, from: fileURL($0)) }
          ?? BaseSourceConfiguration()
        let requests = settings.thirdParty.filter {
          ["tart-guest-agent", "buildkite-agent@3", "otel-cli"].contains($0.name)
        }
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(
          await BaseTapResolution.run(
            requests: requests, target: .init(version: targetVersion, build: targetBuild),
            sources: mirrors,
            output: fileURL(output), cache: cache.map(fileURL), cancellation: cancellation.token))
      }
    }

    struct Inputs: ParsableArguments {
      @Option var plan: String
      @Option var inputs: String
    }

    struct Verify: ParsableCommand {
      @OptionGroup var inputs: Inputs
      func run() throws {
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(
          BaseTapInputs.verify(
            plan: fileURL(inputs.plan), inputs: fileURL(inputs.inputs),
            cancellation: cancellation.token))
      }
    }

    struct Install: ParsableCommand {
      @OptionGroup var inputs: Inputs
      @Option var source: String
      @Option var output: String
      @Option var username = "admin"
      func run() throws {
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(
          BaseTaps.run(
            source: fileURL(source), plan: fileURL(inputs.plan), inputs: fileURL(inputs.inputs),
            output: fileURL(output), username: username, cancellation: cancellation.token))
      }
    }
  }

  struct Packages: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Validate or install resolved local Bundler and npm packages.",
      subcommands: [Runtimes.self, Resolve.self, Verify.self, Install.self])

    struct Runtimes: ParsableCommand {
      static let configuration = CommandConfiguration(
        abstract: "Inspect target runtime versions without executing software from the archives.")
      @Option var resolution: String
      @Option var bottles: String
      @Option var nodeFormula: String
      @Option var rubyPlan: String
      @Option var rubyInputs: String
      @Option var output: String

      func run() throws {
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(
          BaseRuntimeInputs.run(
            resolution: fileURL(resolution), bottles: fileURL(bottles), nodeFormula: nodeFormula,
            rubyPlan: fileURL(rubyPlan), rubyInputs: fileURL(rubyInputs), output: fileURL(output),
            cancellation: cancellation.token))
      }
    }

    struct Resolve: AsyncParsableCommand {
      static let configuration = CommandConfiguration(
        abstract: "Resolve and download target-compatible Bundler, yarn and pnpm inputs.")
      @Option var targetVersion: String
      @Option var targetBuild: String
      @Option var rubyVersion: String
      @Option var rubygemsVersion: String
      @Option var nodeFormula: String
      @Option var nodeVersion: String
      @Option var npmVersion: String
      @Option var bundlerVersion: String?
      @Option var config: String?
      @Option var cache: String?
      @Option var output: String

      func run() async throws {
        let settings =
          try config.map { try JSON.read(BaseConfiguration.self, from: fileURL($0)) }
          ?? BaseConfiguration()
        try settings.validate()
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(
          await BasePackageResolution.run(
            requests: settings.npm, bundlerVersion: bundlerVersion,
            target: MacOSRelease(version: targetVersion, build: targetBuild),
            rubyVersion: rubyVersion,
            nodeFormula: nodeFormula,
            runtimes: .init(node: nodeVersion, npm: npmVersion, rubygems: rubygemsVersion),
            output: fileURL(output), cache: cache.map(fileURL), cancellation: cancellation.token))
      }
    }

    struct Inputs: ParsableArguments {
      @Option var plan: String
      @Option var inputs: String
    }

    struct Verify: ParsableCommand {
      @OptionGroup var inputs: Inputs
      func run() throws {
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(
          BasePackageInputs.verify(
            plan: fileURL(inputs.plan), inputs: fileURL(inputs.inputs),
            cancellation: cancellation.token))
      }
    }

    struct Install: ParsableCommand {
      @OptionGroup var inputs: Inputs
      @Option var source: String
      @Option var output: String
      @Option var username = "admin"
      func run() throws {
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(
          BasePackages.run(
            source: fileURL(source), plan: fileURL(inputs.plan),
            inputs: fileURL(inputs.inputs), output: fileURL(output), username: username,
            cancellation: cancellation.token))
      }
    }
  }

  struct Ruby: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Build resolved Ruby sources using the target toolchain without booting.",
      subcommands: [Resolve.self, Verify.self, Install.self])

    struct Resolve: AsyncParsableCommand {
      static let configuration = CommandConfiguration(
        abstract: "Resolve Ruby sources from a target-compatible ruby-build bottle.")
      @Option var config: String?
      @Option var resolution: String
      @Option var bottles: String
      @Option var cache: String?
      @Option var output: String
      @Option var jobs = 4

      func run() async throws {
        let settings =
          try config.map { try JSON.read(BaseConfiguration.self, from: fileURL($0)) }
          ?? BaseConfiguration()
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(
          await BaseRubyResolution.run(
            configuration: settings, resolution: fileURL(resolution), bottles: fileURL(bottles),
            output: fileURL(output), cache: cache.map(fileURL), jobs: jobs,
            cancellation: cancellation.token))
      }
    }

    struct Inputs: ParsableArguments {
      @Option var plan: String
      @Option var inputs: String
    }

    struct Verify: ParsableCommand {
      @OptionGroup var inputs: Inputs
      func run() throws {
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(
          BaseRuby.verify(
            plan: fileURL(inputs.plan), inputs: fileURL(inputs.inputs),
            cancellation: cancellation.token))
      }
    }

    struct Install: ParsableCommand {
      @OptionGroup var inputs: Inputs
      @Option var source: String
      @Option var output: String
      @Option var username = "admin"
      func run() throws {
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(
          BaseRuby.run(
            source: fileURL(source), plan: fileURL(inputs.plan),
            inputs: fileURL(inputs.inputs), output: fileURL(output), username: username,
            cancellation: cancellation.token))
      }
    }
  }

  struct Bottles: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Download, validate or install resolved Homebrew bottles.",
      subcommands: [Download.self, Verify.self, VerifyRuntime.self, InstallGuest.self, Install.self])

    struct Download: AsyncParsableCommand {
      @Option var resolution: String
      @Option var formula: [String] = []
      @Option var output: String
      @Option(help: "Replay only these cached bottles and OCI indexes; never use the network.")
      var cache: String?
      @Option(help: "Reuse completed bottles from a stopped download of the same resolution.")
      var reuse: String?

      func run() async throws {
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(
          await HomebrewBottleDownload.run(
            resolution: fileURL(resolution), names: formula, output: fileURL(output),
            cache: cache.map(fileURL), reuse: reuse.map(fileURL), cancellation: cancellation.token))
      }
    }

    struct Inputs: ParsableArguments {
      @Option var resolution: String
      @Option var bottles: String
      @Option var formula: [String] = []
    }

    struct InstallGuest: ParsableCommand {
      static let configuration = CommandConfiguration(
        abstract: "Install verified bottles on an empty, normally booted Base factory VM.")
      @OptionGroup var inputs: Inputs
      @Option var selectionSha256: String
      @Option var output: String

      func run() throws {
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(
          HomebrewGuestFactory.run(
            resolution: fileURL(inputs.resolution), bottles: fileURL(inputs.bottles),
            names: inputs.formula, expectedSHA256: selectionSha256, output: fileURL(output),
            cancellation: cancellation.token))
      }
    }

    struct VerifyRuntime: ParsableCommand {
      static let configuration = CommandConfiguration(
        abstract: "Verify installed Homebrew bottles and development tools in a normally booted guest.")
      @Option var selection: String
      @Option var selectionSha256: String
      @Option var output: String

      func run() throws {
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(
          HomebrewRuntimeVerification.run(
            selection: fileURL(selection), sha256: selectionSha256, output: fileURL(output),
            cancellation: cancellation.token))
      }
    }

    struct Verify: ParsableCommand {
      @OptionGroup var inputs: Inputs
      func run() throws {
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(
          HomebrewBottleInputs.load(
            resolution: fileURL(inputs.resolution), bottles: fileURL(inputs.bottles),
            names: inputs.formula, cancellation: cancellation.token))
      }
    }

    struct Install: ParsableCommand {
      @OptionGroup var inputs: Inputs
      @Option var source: String
      @Option var output: String
      @Option var username = "admin"
      @OptionGroup var layer: SoftwareLayerOptions
      @Option(help: "Trusted release recipe for a qualified software layer.") var softwareLayerRecipe: String?
      @Flag(help: "Run upstream post-install methods and target software probes.") var postInstall =
        false
      func run() throws {
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(
          BaseBottles.run(
            source: fileURL(source),
            resolution: fileURL(inputs.resolution), bottles: fileURL(inputs.bottles),
            names: inputs.formula, output: fileURL(output), username: username,
            postInstall: postInstall, softwareLayer: try layer.request(recipe: softwareLayerRecipe.map(fileURL)),
            cancellation: cancellation.token))
      }
    }
  }

  struct Bootstrap: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Resolve, stage, or install verified Homebrew bootstrap inputs.",
      subcommands: [Resolve.self, Stage.self, Install.self, InstallGuest.self],
      defaultSubcommand: Install.self)

    struct Resolve: AsyncParsableCommand {
      @Option var targetVersion: String
      @Option var targetBuild: String
      @Option var homebrewVersion: String?
      @Option var coreRevision: String?
      @Option var sources: String?
      @Option var cache: String?
      @Option var output: String

      func run() async throws {
        let settings =
          try sources.map { try JSON.read(BaseSourceConfiguration.self, from: fileURL($0)) }
          ?? BaseSourceConfiguration()
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(
          await BaseBootstrapResolution.run(
            target: MacOSRelease(version: targetVersion, build: targetBuild),
            version: homebrewVersion, coreRevision: coreRevision,
            sources: settings, output: fileURL(output), cache: cache.map(fileURL),
            cancellation: cancellation.token))
      }
    }

    struct Stage: ParsableCommand {
      static let configuration = CommandConfiguration(
        abstract: "Stage a verified Homebrew prefix for installation in a booted guest.")
      @Option(help: "Directory containing the pinned Base input archive.") var archive: String
      @Option(
        help: "New staging directory. The guest prefix is written under payload/opt/homebrew.")
      var output: String

      func run() throws {
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(
          BaseBootstrap.stage(
            archive: fileURL(archive), output: fileURL(output), cancellation: cancellation.token))
      }
    }

    struct InstallGuest: ParsableCommand {
      static let configuration = CommandConfiguration(
        abstract: "Install the pinned staged prefix inside a fresh, booted macOS guest.")
      @Option var staged: String
      @Option(
        name: .customLong("staging-journal-sha256"),
        help: "SHA-256 of the staging journal from the construction host.")
      var stagingJournalSHA256: String
      @Option var username = "admin"
      @Option(help: "Fresh evidence directory inside the guest.") var output: String

      func run() throws {
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(
          BaseGuestBootstrap.install(
            staged: fileURL(staged), stagingJournalSHA256: stagingJournalSHA256,
            output: fileURL(output), username: username, cancellation: cancellation.token))
      }
    }

    struct Install: ParsableCommand {
      @Option var source: String
      @Option var archive: String
      @Option var output: String
      @Option var username = "admin"
      func run() throws {
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(
          BaseBootstrap.run(
            source: fileURL(source), archive: fileURL(archive), output: fileURL(output),
            username: username, cancellation: cancellation.token))
      }
    }
  }

  struct Static: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Apply and audit the static Base layer on a cloned Vanilla bundle.")
    @Option var source: String
    @Option var runner: String
    @Option var runnerRelease: String
    @Option var knownHosts: String
    @Option var output: String
    @Option var username = "admin"
    @Option var nodeFormula = "node@24"
    func run() throws {
      let cancellation = try CancellationScope()
      defer { withExtendedLifetime(cancellation) {} }
      try printJSON(
        BaseStaticLayer.run(
          source: fileURL(source), runner: fileURL(runner),
          release: fileURL(runnerRelease), knownHosts: fileURL(knownHosts), output: fileURL(output),
          username: username, nodeFormula: nodeFormula, cancellation: cancellation.token))
    }
  }

  struct Defaults: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Print the default Base configuration; omitted versions resolve dynamically.")
    func run() throws { try printJSON(BaseConfiguration()) }
  }

  struct Resolve: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Resolve core formula metadata and sources; does not install packages.")
    @Option var targetVersion: String
    @Option var targetBuild: String
    @Option var config: String?
    @Option var formula: [String] = []
    @Option var metadata: String?
    @Option(
      help: "Require this explicit target Xcode configuration instead of CLT-only resolution.")
    var xcodeConfig: String?
    @Option var output: String

    func run() async throws {
      guard config == nil || formula.isEmpty else {
        throw ValidationError("Use --config or --formula, not both")
      }
      let settings =
        try config.map { try JSON.read(BaseConfiguration.self, from: fileURL($0)) }
        ?? BaseConfiguration()
      try settings.validate()
      let cancellation = try CancellationScope()
      defer { withExtendedLifetime(cancellation) {} }
      try printJSON(
        await HomebrewResolution.run(
          requests: formula.isEmpty ? settings.formulae : formula.map { PackageRequest(name: $0) },
          target: MacOSRelease(version: targetVersion, build: targetBuild), output: fileURL(output),
          metadata: metadata.map(fileURL),
          xcode: try xcodeConfig.map { try JSON.read(XcodeConfiguration.self, from: fileURL($0)) },
          cancellation: cancellation.token))
    }
  }

  struct Archive: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Preserve and verify portable, self-contained input snapshots.",
      subcommands: [Create.self, Verify.self])

    struct Create: ParsableCommand {
      @Option var spec: String
      @Option var output: String
      func run() throws {
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(
          BaseInputArchive.create(
            specification: fileURL(spec), output: fileURL(output), cancellation: cancellation.token)
        )
      }
    }

    struct Verify: ParsableCommand {
      @Argument var directory: String
      func run() throws {
        let cancellation = try CancellationScope()
        defer { withExtendedLifetime(cancellation) {} }
        try printJSON(BaseInputArchive.verify(fileURL(directory), cancellation: cancellation.token))
      }
    }
  }
}

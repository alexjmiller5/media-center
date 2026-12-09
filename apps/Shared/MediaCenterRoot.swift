import MediaKit
import SwiftUI

struct MediaCenterRoot: View {
  @Bindable var model: MediaCenterModel
  @Environment(\.openURL) private var openURL
  var body: some View {
    Group {
      if let library = model.library, model.workspace.connection == library.connection.identity { MediaLibraryView(model: model, library: library) }
      else if !model.hasStarted || model.starting {
        ProgressView("Opening media").accessibilityIdentifier("launch.loading")
      } else {
        // Scrolls so the keyboard and failure details never truncate the connect text.
        ScrollView { VStack(alignment: .leading, spacing: 20) {
          Text("Media Center").font(.largeTitle.bold())
          Text("A place for what you want to read and watch.").foregroundStyle(.secondary)
          Text("Connect to Soma").font(.title2.bold())
          TextField("HTTPS service address", text: $model.endpoint).textFieldStyle(.roundedBorder).accessibilityIdentifier("enroll.endpoint")
          if let approval = model.enrollment?.approval {
            Text("Approve this device in Soma. Verify the code:")
            Text(approval.code).font(.title.monospaced()).textSelection(.enabled)
            Button("Open approval") { openURL(approval.url) }
            Button("Cancel") { Task { await model.disconnect() } }
          } else {
            TextField("Soma enrollment profile (optional)", text: $model.enrollmentProfile)
              .textFieldStyle(.roundedBorder).autocorrectionDisabled().accessibilityIdentifier("enroll.profile")
            Button("Connect") { if let url = model.begin() { openURL(url) } }.buttonStyle(.borderedProminent).disabled(model.starting)
          }
          if let error = model.error { Text(error).foregroundStyle(.errorText) }
          if model.enrollment?.state == .expired { Text("Approval expired. Connect again to request a new code.") }
          if model.enrollment?.state == .failed {
            Text("Soma refused this device, or its media configuration is invalid. Nothing was connected; check the service setup, then connect again.").foregroundStyle(.errorText)
            if let failure = model.enrollment?.failure { Text(failure).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled).accessibilityIdentifier("enroll.failure") }
          }
          if model.enrollment?.cleanupPending == true {
            Text("A previous device credential is not confirmed revoked yet. Media Center retries each time it opens.").foregroundStyle(.secondary)
            if let detail = model.enrollment?.cleanupDetail { Text(detail).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled) }
          }
          if model.starting { ProgressView() }
        }.padding(32).frame(maxWidth: 480).frame(maxWidth: .infinity) }.defaultScrollAnchor(.center)
      }
    }.safeAreaInset(edge: .top, alignment: .trailing, spacing: 0) {
      #if DEBUG
      if let fixture = model.startupFixture {
        VStack(alignment: .trailing) {
          Text(fixture.receiptError ?? fixture.readiness).font(.caption.monospaced())
            .accessibilityIdentifier("startup.fixture.readiness")
            .onAppear {
              if model.workspace.isBrowsingSnapshot, let count = model.library?.visible.count, count > 0,
                !fixture.events.contains(where: { $0.name == "cache-view-ready" }) {
                fixture.record("cache-view-ready", visible: count)
              }
            }
            .onChange(of: model.library?.visible.count) { _, count in
              if model.workspace.isBrowsingSnapshot, let count, count > 0,
                !fixture.events.contains(where: { $0.name == "cache-view-ready" }) {
                fixture.record("cache-view-ready", visible: count)
              }
            }
            .onChange(of: fixture.events.last?.name) { _, event in
              if event == "refresh-completed" { fixture.record("refresh-view-ready", visible: model.library?.visible.count) }
            }
          VStack(alignment: .trailing, spacing: 8) {
            if fixture.waiting {
              Button("Allow synthetic session") {
                do { try fixture.accept() } catch { model.error = "Synthetic session failed." }
              }.accessibilityIdentifier("startup.fixture.allow")
              Button("Deny synthetic session") { fixture.deny() }.accessibilityIdentifier("startup.fixture.deny")
            } else if let library = model.library, model.workspace.isOnline {
              if fixture.waitingForRefresh {
                Button("Release fixture refresh") { fixture.releaseRefresh() }.accessibilityIdentifier("startup.fixture.releaseRefresh")
              } else {
                Button("Hold fixture refresh") { Task { await fixture.refresh(library) } }.accessibilityIdentifier("startup.fixture.refresh").disabled(!fixture.canHoldRefresh)
              }
            }
          }
        }.buttonStyle(.bordered).padding().frame(maxWidth: .infinity, alignment: .trailing).background(.regularMaterial)
      }
      #endif
    }.onChange(of: model.workspace.error) { _, error in
      if error == .revoked || error == .profileChanged { Task { await model.disconnect(); model.error = error == .revoked ? "This device’s access was revoked. Reconnect to continue." : "Your media configuration changed. Reconnect to validate access." } }
    }.task { await model.start() }
      .task(id: model.enrollment?.state) { if model.enrollment?.state == .waiting { await model.poll() } }
  }
}

struct MediaLibraryView: View {
  @Bindable var model: MediaCenterModel
  @Bindable var library: MediaLibrary
  @State private var selection: MediaDetailSelection?
  @State private var sourceSelection: SourceDetailSelection?
  @State private var showFilters = false
  @State private var showAdd = false
  @State private var showDrafts = false
  @State private var showSettings = false
  #if os(macOS)
  @State private var selectedItems = Set<MediaIdentity>()
  @State private var savingSelection = false
  @State private var selectionResults: [BulkEditResult] = []
  @State private var selectionSaved = true
  #endif
  var body: some View {
    #if os(macOS)
    NavigationSplitView {
      VStack(alignment: .leading, spacing: 6) {
        Text("MEDIA CENTER").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.bottom, 18)
        ForEach(LibrarySection.allCases, id: \.self) { section in
          Button { library.section = section; selection = nil; Task { await library.refresh() } } label: {
            Label(section.rawValue.capitalized, image: "nav." + section.rawValue).font(.body.weight(library.section == section ? .semibold : .regular)).frame(maxWidth: .infinity, alignment: .leading).padding(10).contentShape(Rectangle())
          }.buttonStyle(.plain).background(library.section == section ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .accessibilityAddTraits(library.section == section ? .isSelected : []).accessibilityIdentifier("nav.\(section.rawValue)")
        }
        Spacer()
        Button("Connection") { showSettings = true }
      }.padding(18).navigationSplitViewColumnWidth(min: 170, ideal: 190)
    } detail: { content }
    .sheet(item: $selection) { id in MediaDetailView(model: model, library: library, identity: id.id) }
    .sheet(isPresented: $showFilters) { FeedFiltersView(library: library) }
    .sheet(isPresented: $showAdd) { MediaCaptureView(library: library) }
    .sheet(isPresented: $showDrafts) { MediaDraftsView(library: library) }
    .sheet(item: $sourceSelection) { SourceDetailsView(library: library, identity: $0.id) }
    .sheet(isPresented: $showSettings) { connection }
    #else
    TabView(selection: $library.section) {
      ForEach(LibrarySection.allCases, id: \.self) { section in
        NavigationStack { content }
          .tabItem { Label(section.rawValue.capitalized, image: "nav." + section.rawValue) }.tag(section).accessibilityIdentifier("nav.\(section.rawValue)")
      }
    }.onChange(of: library.section) { _, _ in selection = nil; Task { await library.refresh() } }
    .sheet(item: $selection) { id in NavigationStack { MediaDetailView(model: model, library: library, identity: id.id) } }
    .sheet(isPresented: $showFilters) { FeedFiltersView(library: library) }
    .sheet(isPresented: $showAdd) { MediaCaptureView(library: library) }
    .sheet(isPresented: $showDrafts) { MediaDraftsView(library: library) }
    .sheet(item: $sourceSelection) { SourceDetailsView(library: library, identity: $0.id) }
    .sheet(isPresented: $showSettings) { connection }
    #endif
  }
  private var connection: some View {
    ScrollView { VStack(alignment: .leading, spacing: 18) {
      Text("Connection").font(.title2.bold())
      Text(library.connection.identity.endpoint.absoluteString).textSelection(.enabled)
      Text(library.workspace.isOnline ? "Connected" : "Offline - cached pages only")
      Text("Disconnect revokes this device’s access. Your unsent drafts remain on this device.").foregroundStyle(.secondary)
      Button("Disconnect", role: .destructive) { Task { await model.disconnect(); showSettings = false } }
      Button("Done") { showSettings = false }
    }.padding(28) }.frame(minWidth: 320, minHeight: 360)
  }
  private var content: some View {
    VStack(spacing: 0) {
      if !library.workspace.isOnline {
        HStack {
          Text("Offline - viewing cached media. Reconnect before making changes.").font(.callout)
          Spacer()
          Button("Try again") { Task { await model.retry() } }.disabled(model.starting || library.loading).accessibilityIdentifier("offline.retry")
        }.padding().frame(maxWidth: .infinity).background(.yellow.opacity(0.12))
      }
      if let message = library.message { Text(message).font(.callout).padding().foregroundStyle(.errorText) }
      #if os(macOS)
      HStack {
        Text("\(selectedItems.count) selected").font(.caption).foregroundStyle(.secondary)
        Spacer()
        Button("Open") { if let id = selectedItems.first { selection = .init(id: id) } }.keyboardShortcut(.return, modifiers: []).disabled(selectedItems.count != 1).accessibilityIdentifier("selection.open")
        Button("Save selected") { saveSelection(true) }.keyboardShortcut("s", modifiers: [.command, .shift]).disabled(!canSaveSelection).accessibilityIdentifier("selection.save")
        Button("Unsave selected") { saveSelection(false) }.disabled(!canSaveSelection).accessibilityIdentifier("selection.unsave")
      }.padding(12)
      List(selection: $selectedItems) { rows }
        .contextMenu(forSelectionType: MediaIdentity.self) { ids in
          Button("Open details") { if ids.count == 1, let id = ids.first { selection = .init(id: id) } }.disabled(ids.count != 1)
        } primaryAction: { ids in
          if ids.count == 1, let id = ids.first { selection = .init(id: id) }
        }
        .onChange(of: library.section) { _, _ in selectedItems.removeAll(); selectionResults = [] }
        .onChange(of: displayedIDs) { _, ids in selectedItems.formIntersection(ids) }
      if savingSelection { ProgressView("Updating selected items") }
      if !selectionResults.isEmpty {
        Text("\(selectionSaved ? "Saved" : "Unsaved") \(selectionResults.filter(\.committed).count) of \(selectionResults.count) selected items").padding(8)
        ForEach(selectionResults.filter { !$0.committed }) { result in Text("Could not update \(result.title). Review Drafts before trying again.").foregroundStyle(.errorText).padding(8) }
      }
      #if DEBUG
      if let synthetic = model.synthetic { Text("Writes: \(synthetic.writeAttempts)").font(.caption).accessibilityIdentifier("fixture.writes").padding(8) }
      #endif
      #else
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 12) { rows }
          .padding(24).frame(maxWidth: 850).frame(maxWidth: .infinity)
      }
      #endif
    }.navigationTitle(library.section.rawValue.capitalized)
      #if os(iOS)
      .searchable(text: $library.preferences.search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search loaded media")
      #else
      .searchable(text: $library.preferences.search, prompt: "Search loaded media")
      #endif
      .toolbar {
        ToolbarItem { Button("Filters") { showFilters = true }.accessibilityIdentifier("feed.filters") }
        ToolbarItem { Button("Add") { showAdd = true }.accessibilityIdentifier("media.add") }
        ToolbarItem { Button("Drafts") { showDrafts = true }.accessibilityIdentifier("media.drafts") }
        ToolbarItem { Button("Refresh") { Task { await library.refresh() } }.disabled(library.loading) }
        #if os(iOS)
        ToolbarItem { Button("Connection") { showSettings = true } }
        #endif
      }
  }
  private func sourceRow(_ source: MediaSource) -> some View {
    HStack {
      VStack(alignment: .leading) {
        Text(source.title).font(.headline)
        Text(source.followed ? "Following" : "Not following").foregroundStyle(.secondary)
      }
      Spacer()
      Button("Details") { sourceSelection = .init(id: source.identity) }
        .accessibilityLabel("Details for " + source.title)
        .accessibilityIdentifier("source.\(source.identity.kind.rawValue).\(source.identity.id)")
      if library.canFollow(source.identity) {
        Button(source.followed ? "Unfollow" : "Follow") {
          Task { await library.follow(source.identity, value: !source.followed) }
        }
        .disabled(library.loading)
        .accessibilityLabel((source.followed ? "Unfollow " : "Follow ") + source.title)
      }
    }.padding(18).background(.background, in: RoundedRectangle(cornerRadius: 12)).selectionDisabled(true)
  }
  @ViewBuilder private var rows: some View {
    Text(subtitle).foregroundStyle(.secondary).padding(.bottom, 10).selectionDisabled(true)
    if library.section == .sources {
      let sources = library.sources.filter { !$0.isDeleted }
      ForEach(sources.filter { $0.identity.kind != .podcast }, id: \.identity, content: sourceRow)
      let podcasts = sources.filter { $0.identity.kind == .podcast }
      if !podcasts.isEmpty {
        Text("Podcasts").font(.headline).accessibilityAddTraits(.isHeader)
        ForEach(podcasts, id: \.identity, content: sourceRow)
      }
    } else if library.section == .feed {
      ForEach(library.cards) { card in
        mediaRow(card.identity, content: MediaCardView(item: card.item, kind: card.identity.kind, title: card.title, subtitle: card.nextEpisode.map { "Next: \($0.title)" } ?? card.sourceTitle, reasons: card.reasons, artwork: card.artworkItem))
      }
    } else {
      ForEach(library.matchingItems, id: \.identity) { item in
        mediaRow(item.identity, content: MediaCardView(item: item, kind: item.identity.kind, title: item.title, subtitle: library.sources.first { $0.identity == item.source && !$0.isDeleted }?.title, reasons: []))
      }
    }
    if library.loading { ProgressView().frame(maxWidth: .infinity) }
    if !library.loading && (library.section == .feed ? library.cards.isEmpty : library.matchingItems.isEmpty) && library.section != .sources {
      VStack(alignment: .leading, spacing: 8) {
        Text(library.section == .feed ? "Nothing waiting right now" : "No matching items on this page").font(.title3.bold())
        Text(library.section == .feed ? "Follow sources or save something from your Library. New releases will join this feed." : "Change your filters or load more catalog items.").foregroundStyle(.secondary)
      }.padding(24)
    }
    if library.hasMore { Button("Load more") { Task { await library.loadMore() } }.disabled(library.loading).frame(maxWidth: .infinity) }
    if library.incomplete { Text("Some sources or pages have not been loaded. These results may be incomplete.").font(.footnote).foregroundStyle(.secondary) }
    #if DEBUG && os(iOS)
    if let synthetic = model.synthetic { Text("Writes: \(synthetic.writeAttempts)").font(.caption).accessibilityIdentifier("fixture.writes") }
    #endif
  }
  @ViewBuilder private func mediaRow(_ id: MediaIdentity, content: MediaCardView) -> some View {
    #if os(macOS)
    content.tag(id).accessibilityElement(children: .combine).accessibilityIdentifier("item.\(id.kind.rawValue).\(id.id)").listRowSeparator(.hidden)
    #else
    Button { selection = .init(id: id) } label: { content }
      .buttonStyle(.plain).accessibilityIdentifier("item.\(id.kind.rawValue).\(id.id)")
    #endif
  }
  #if os(macOS)
  private var displayedIDs: Set<MediaIdentity> {
    Set(library.section == .feed ? library.cards.map(\.identity) : library.section == .sources ? [] : library.matchingItems.map(\.identity))
  }
  private var canSaveSelection: Bool {
    !selectedItems.isEmpty && !savingSelection && selectedItems.allSatisfy { library.canEdit($0, role: "saved") }
  }
  private func saveSelection(_ value: Bool) {
    guard canSaveSelection else { return }
    let ids = selectedItems.sorted { ($0.kind.rawValue, $0.id) < ($1.kind.rawValue, $1.id) }
    savingSelection = true; selectionResults = []; selectionSaved = value
    Task { selectionResults = await library.save(ids, value: value); savingSelection = false }
  }
  #endif
  private var subtitle: String {
    switch library.section {
    case .feed: "Saved for later, in progress, and new from your sources."
    case .library: "Your catalog. Saving adds an item to your feed."
    case .history: "What you’ve explicitly finished, stopped, or partly watched."
    case .sources: "The sources behind your feed."
    }
  }
}

private struct MediaDetailSelection: Identifiable { let id: MediaIdentity }
private struct SourceDetailSelection: Identifiable { let id: SourceIdentity }

struct MediaCardView: View {
  let item: MediaItem
  let kind: MediaKind
  @Environment(\.dynamicTypeSize) private var textSize
  let title: String
  let subtitle: String?
  let reasons: Set<FeedReason>
  var artwork: MediaItem? = nil
  var body: some View {
    // At accessibility sizes the artwork stacks above the text so titles keep a readable width.
    (textSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14)) : AnyLayout(HStackLayout(alignment: .top, spacing: 18))) {
      let imageItem = artwork ?? item
      if let image = imageItem.imageURL {
        // Episode stills and video thumbnails are 16:9.
        let wide = imageItem.identity.kind == .youtubeVideo || imageItem.identity.kind == .tvEpisode
        AsyncImage(url: image) { phase in
          if let image = phase.image { image.resizable().scaledToFill() }
          else { Color.accentColor.opacity(0.08) }
        }.frame(width: wide ? 128 : 88, height: wide ? 72 : 88).clipped().clipShape(RoundedRectangle(cornerRadius: 8)).accessibilityHidden(true)
      }
      VStack(alignment: .leading, spacing: 7) {
        Text(kindLabel(kind)).textCase(.uppercase).font(.caption.weight(.medium)).foregroundStyle(.secondary)
        Text(title).font(.title3.weight(.semibold)).foregroundStyle(.primary).multilineTextAlignment(.leading)
        if let subtitle { Text(subtitle).font(.callout).foregroundStyle(.secondary) }
        // One wrapping line that breaks between facts, never inside one ("New release" stays whole).
        Text(facts.map { $0.replacingOccurrences(of: " ", with: "\u{00A0}") }.joined(separator: "   "))
          .font(.caption).foregroundStyle(.secondary).accessibilityLabel(facts.joined(separator: ", "))
        if let label = item.seriesLabel, !label.isQuiet { Text(label.text).font(.caption.weight(.semibold)).foregroundStyle(.tint) }
      }
      Spacer(minLength: 0)
    }.padding(20).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()).background(.background, in: RoundedRectangle(cornerRadius: 14))
      .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.primary.opacity(0.08)))
  }
  private var facts: [String] {
    var facts = [item.status]
    if let duration = item.durationMinutes { facts.append("\(Int(duration.rounded())) min") }
    if reasons.contains(.saved) { facts.append("Saved") }
    if reasons.contains(.newRelease) { facts.append("New release") }
    if let label = item.seriesLabel, label.isQuiet { facts.append(label.text) }
    return facts
  }
}

private func kindLabel(_ kind: MediaKind) -> String {
  switch kind { case .article: "Article"; case .youtubeVideo: "Video"; case .tvShow: "TV show"; case .tvEpisode: "TV episode"; case .movie: "Film"; case .podcastEpisode: "Podcast episode"; case .podcastRelease: "Podcast release"; case .book: "Book" }
}

struct FeedFiltersView: View {
  @Bindable var library: MediaLibrary
  @Environment(\.dismiss) private var dismiss
  var body: some View {
    NavigationStack {
      Form {
        Section("Media") {
          ForEach(MediaKind.allCases.filter { $0 != .tvEpisode && (library.section == .library || !$0.isLibraryOnly) }, id: \.self) { kind in
            let configured = library.connection.bindings.items[kind.rawValue] != nil || (kind == .tvShow && library.connection.bindings.items[MediaKind.tvEpisode.rawValue] != nil)
            Toggle(kindLabel(kind), isOn: Binding(get: { library.preferences.kinds.contains(kind) }, set: { value in
              if value { library.preferences.kinds.insert(kind) } else { library.preferences.kinds.remove(kind) }
            })).disabled(!configured).accessibilityIdentifier("filter.\(kind.rawValue)")
            if !configured { Text("\(kindLabel(kind)) is not configured in Soma").font(.footnote).foregroundStyle(.secondary) }
          }
          if library.section == .library {
            Button("All types") { library.preferences.kinds = [] }
              .disabled(library.preferences.kinds.isEmpty).accessibilityIdentifier("filter.all")
          } else {
            Text("No selection includes every type.").font(.footnote).foregroundStyle(.secondary)
          }
          Toggle("Include Shorts", isOn: $library.preferences.includeShorts)
        }
        StreamingFilterControls(library: library)
        Section("Order") { Picker("Sort", selection: $library.preferences.sort) { ForEach(FeedSort.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) } } }
        Section("Sources") {
          ForEach(library.sources.filter { !$0.isDeleted }, id: \.identity) { source in
            Toggle(source.title, isOn: Binding(get: { library.preferences.sources.contains(source.identity) }, set: { value in
              if value { library.preferences.sources.insert(source.identity) } else { library.preferences.sources.remove(source.identity) }
            }))
          }
        }
        if library.section == .feed {
          Section("Frequently Watched") {
            if let preset = library.preferences.frequentlyWatched {
              if preset.active {
                Button("Clear preset filter") { library.setFrequentlyWatchedActive(false) }
              } else {
                Button("Apply preset") { library.setFrequentlyWatchedActive(true) }
              }
            }
            Button("Save selected YouTube channels") { library.saveFrequentlyWatchedSelection() }
              .disabled(!library.canSaveFrequentlyWatched)
          }
        }
        Section("Statuses") {
          ForEach(Array(Set(library.connection.bindings.items.values.flatMap { $0.statuses.keys })).sorted(), id: \.self) { status in
            Toggle(status, isOn: Binding(get: { library.preferences.statuses.contains(status) }, set: { value in
              if value { library.preferences.statuses.insert(status) } else { library.preferences.statuses.remove(status) }
            }))
          }
        }
      }.formStyle(.grouped).navigationTitle(library.section == .library ? "Library filters" : "Feed filters").toolbar { ToolbarItem { Button("Done") { dismiss(); Task { await library.applyFilters() } }.accessibilityIdentifier("filters.done") } }
    }.frame(minWidth: 320, minHeight: 420)
  }
}

struct SourceDetailsView: View {
  @Bindable var library: MediaLibrary
  let identity: SourceIdentity
  @Environment(\.dismiss) private var dismiss
  @State private var date = Date()
  @State private var applying = false
  @State private var result: String?
  @State private var releases: [MediaItem]?
  @State private var releaseLoadFailed = false
  private var source: MediaSource? { library.sources.first { $0.identity == identity } }
  var body: some View {
    ScrollView { VStack(alignment: .leading, spacing: 18) {
      Text(source?.title ?? "Source details").font(.title2.bold())
      Text(source?.followed == true ? "Following" : "Not following").foregroundStyle(.secondary)
      if identity.kind == .podcast {
        if let source, library.canFollow(identity) {
          Button(source.followed ? "Unfollow" : "Follow") {
            Task {
              applying = true
              result = await library.follow(identity, value: !source.followed) ? nil : library.message ?? "Could not confirm the change."
              applying = false
            }
          }.disabled(applying || library.loading)
        }
        Text("Recent episodes").font(.headline).accessibilityAddTraits(.isHeader)
        if let releases {
          if releases.isEmpty { Text("No episodes available yet.").foregroundStyle(.secondary) }
          ForEach(releases, id: \.identity) { episode in
            if let url = episode.url { Link(episode.title, destination: url) }
          }
        } else if releaseLoadFailed {
          Text("Could not load recent episodes.").foregroundStyle(.secondary)
        } else { ProgressView() }
      } else {
        Text("The feed includes releases from this date onward. Older items remain in the Library and can be saved individually.").foregroundStyle(.secondary)
      }
      if source?.followed == true && library.canFollow(identity) {
        DatePicker("Feed starts", selection: $date).accessibilityIdentifier("source.feed-start")
        Button("Update feed start") {
          Task { applying = true; result = await library.setFeedStart(identity, date: date) ? "Updated" : library.message ?? "Could not confirm the change."; applying = false }
        }.disabled(applying || source?.feedSince == date).accessibilityIdentifier("source.apply")
      } else if identity.kind != .podcast { Text("Follow this source before choosing its feed start.") }
      if let result { Text(result) }
      Button("Done") { dismiss() }.disabled(applying).accessibilityIdentifier("source.done")
    }.padding(24) }.frame(minWidth: 320, idealWidth: 480, minHeight: 360)
      .task(id: identity) {
        date = source?.feedSince ?? library.now
        if identity.kind == .podcast {
          do { releases = try await library.recentPodcastReleases(identity) }
          catch is CancellationError { }
          catch { releaseLoadFailed = true }
        }
      }
  }
}

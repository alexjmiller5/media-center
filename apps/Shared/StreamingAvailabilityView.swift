import MediaKit
import SwiftUI

struct StreamingCountryPicker: View {
  @Bindable var library: MediaLibrary
  @State private var requesting = false
  var body: some View {
    Picker("Country", selection: Binding<String>(get: { library.preferences.availability?.region ?? "" }, set: { id in
      Task {
        requesting = true
        _ = await library.selectAvailabilityRegion(id.isEmpty ? nil : id)
        await library.refresh()
        requesting = false
      }
    })) {
      Text("Choose a country").tag("")
      ForEach(library.availabilityRegions) { country in Text(country.name).tag(country.id) }
    }.pickerStyle(.menu).disabled(requesting).accessibilityIdentifier("availability.country")
  }
}

struct StreamingFilterControls: View {
  @Bindable var library: MediaLibrary
  var body: some View {
    if library.streaming.configured {
      Section("Streaming availability") {
        StreamingCountryPicker(library: library)
        ForEach(AvailabilityOfferType.allCases, id: \.self) { type in
          Toggle(type.rawValue, isOn: Binding(get: { library.preferences.availability?.offerTypes.contains(type) == true }, set: { on in
            guard var filter = library.preferences.availability else { return }
            if on { filter.offerTypes.insert(type) } else { filter.offerTypes.remove(type) }
            library.preferences.availability = filter
          })).disabled(library.preferences.availability?.region == nil).accessibilityIdentifier("filter.availability.\(type.rawValue)")
        }
        Text("No offer selection includes subscription, rent and buy. Availability refreshes daily; a newly selected country may take up to 24 hours.").font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if let message = library.streaming.message { Text(message).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
      }
      Section("Watch providers") {
        ForEach(library.availabilityProviders) { provider in
          Toggle(provider.name, isOn: Binding(get: { library.preferences.availability?.providerIDs.contains(provider.id) == true }, set: { on in
            guard var filter = library.preferences.availability else { return }
            if on { filter.providerIDs.insert(provider.id) } else { filter.providerIDs.remove(provider.id) }
            library.preferences.availability = filter
          })).disabled(library.preferences.availability?.region == nil).accessibilityIdentifier("filter.provider.\(provider.id)")
        }
        Text("No provider selection includes every provider. Matching requires the same provider and offer type in the selected country.").font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
    }
  }
}

struct StreamingAvailabilityView: View {
  @Bindable var library: MediaLibrary
  let identity: MediaIdentity
  var body: some View {
    if library.streaming.configured {
      VStack(alignment: .leading, spacing: 12) {
        Text("Where to watch").font(.title2.bold())
        StreamingCountryPicker(library: library)
        if library.preferences.availability?.region != nil {
          let state = library.availabilityState(for: identity)
          if let snapshot = state.snapshot {
            if snapshot.offers.isEmpty {
              Text("No subscription, rent or buy offers were returned for this country.")
            } else {
              ForEach(snapshot.offers) { offer in
                VStack(alignment: .leading, spacing: 3) {
                  Text(offer.providerName).font(.headline)
                  Text(offer.type.rawValue).foregroundStyle(.secondary)
                }.accessibilityIdentifier("availability.offer.\(offer.id)")
              }
            }
            Text("Checked \(snapshot.checkedAt.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
            if state.stale { Text("This observation is over 24 hours old.").font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            if state.uncertain { Text("The latest check is uncertain. These are the last verified offers.").font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            if let url = snapshot.sourceURL { Link("Open watch options on TMDB", destination: url).accessibilityIdentifier("availability.watchLink") }
          } else {
            Text("No verified availability for this country yet. Requested countries refresh daily.").foregroundStyle(.secondary)
          }
          Text("Availability data: JustWatch via TMDB.").font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("availability.attribution")
        }
      }.accessibilityIdentifier("availability.details").task(id: library.preferences.availability?.region) {
        await library.streaming.load([identity], region: library.preferences.availability?.region)
      }
    }
  }
}

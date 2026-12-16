//
//  HomeView.swift
//  RoomLog
//
//  Created by 김도연 on 5/4/26.
//

import SwiftUI

struct HomeView: View {
    @Environment(PathStore.self) private var pathStore
    @State private var viewModel: HomeViewModel
    private let homeState: HomeState
    private let houseNamespace: Namespace.ID

    init(provider: HomeUseCaseProvider, homeState: HomeState, houseNamespace: Namespace.ID) {
        self._viewModel = .init(
            wrappedValue: HomeViewModel(provider: provider)
        )
        self.homeState = homeState
        self.houseNamespace = houseNamespace
    }

    var body: some View {
        HouseMapView(
            houses: viewModel.houses,
            mainHouseId: viewModel.mainHouse?.houseId,
            namespace: houseNamespace,
            recenterTrigger: homeState.recenterMapTrigger
        ) { house in
            homeState.selectedHouse = house
            pathStore.homePath.append(.home(.roomList(houseId: house.houseId, houseName: house.name)))
        }
        .task {
            await viewModel.fetchHouses()
            homeState.hasHouses = !viewModel.houses.isEmpty
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Image("Logo")
                    .resizable()
                    .scaledToFit()
                    .frame(height: 28)
            }
            
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    pathStore.homePath.append(.home(.houseList))
                } label: {
                    Image(.houseList)
                }
            }
            
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    viewModel.showCreateSheet = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("집 추가")
            }
        }
        .chatbotEntryButton {
            pathStore.homePath.append(.chatbot)
        }
        .tint(.accent)
        .sheet(isPresented: $viewModel.showCreateSheet) {
            HouseSheet(addressUpdates: viewModel.currentAddressUpdates) { name, address, houseColor, floorColor in
                try await viewModel.createHouse(
                    name: name, address: address,
                    houseColor: houseColor, floorColor: floorColor
                )
                homeState.hasHouses = !viewModel.houses.isEmpty
            }
        }
    }
}

#Preview {
    @Previewable @Namespace var houseNamespace
    NavigationStack {
        HomeView(
            provider: DIContainer.configured().resolve(HomeUseCaseProvider.self),
            homeState: HomeState(),
            houseNamespace: houseNamespace
        )
    }
    .environment(PathStore())
}

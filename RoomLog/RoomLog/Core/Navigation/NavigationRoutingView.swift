//
//  NavigationRoutingView.swift
//  RoomLog
//
//  Created by 김도연 on 3/26/26.
//

import SwiftUI

struct NavigationRoutingView: View {
    @Environment(PathStore.self) private var pathStore
    
    let destination: NavigationDestination
    let container: DIContainer
    
    var body: some View {
        switch destination {
        case .auth(let auth):
            authView(auth)
        case .home(let home):
            homeView(home)
        case .defect(let defect):
            defectView(defect)
        case .myPage(let myPage):
            myPageView(myPage)
        case .chatbot:
            ChatbotView(provider: container.resolve(ChatbotUseCaseProvider.self))
                .toolbarVisibility(.hidden, for: .tabBar)
        }
    }
}

// MARK: - Route Detail Views

private extension NavigationRoutingView {
    @ViewBuilder
    func authView(_ route: NavigationDestination.Auth) -> some View {
        switch route {
        case .signup:
            SignUpView(signUpUseCase: container.resolve(AuthUseCaseProvider.self).signUpUseCase)
        }
    }
    
    @ViewBuilder
    func homeView(_ route: NavigationDestination.Home) -> some View {
        let provider = container.resolve(HomeUseCaseProvider.self)
        switch route {
        case .roomList(let houseId, let houseName):
            RoomListView(
                houseId: houseId,
                houseName: houseName,
                provider: provider,
                processingManager: container.resolve(ScanProcessingManager.self)
            )
        case .roomDetail(let roomId):
            RoomDetailView(
                roomId: roomId,
                provider: provider,
                scanRepository: container.resolve(ScanRepositoryProtocol.self)
            )
        case .scan(let houseId):
            ScanView(
                houseId: houseId,
                processingManager: container.resolve(ScanProcessingManager.self),
                onStartConversion: {
                    _ = pathStore.homePath.popLast()
                }
            )
        case .scanPreview(let fileURL, let scanId, let houseId):
            ScanPreviewView(
                fileURL: fileURL,
                scanId: scanId,
                houseId: houseId,
                provider: provider,
                processingManager: container.resolve(ScanProcessingManager.self)
            )
        case .houseList:
            HouseListView(provider: provider)
        }
    }
    
    @ViewBuilder
    func defectView(_ route: NavigationDestination.Defect) -> some View {
        switch route {
        case .mainView:
            ViewerView(
                homeProvider: container.resolve(HomeUseCaseProvider.self),
                homeState: container.resolve(HomeState.self)
            )
        case .defectList(let houseId):
            DefectListView(houseId: houseId, homeProvider: container.resolve(HomeUseCaseProvider.self))
        case .defectListMain(let roomId):
            DefectView(roomId: roomId, provider: container.resolve(DefectUseCaseProvider.self))
        case .defectAllList(let roomName, let defects):
            DefectAllListView(roomName: roomName, defects: defects)
        case .defectDetail(let defectId, let scrollsToSelfRepair):
            DefectDetailView(
                defectId: defectId,
                scrollsToSelfRepair: scrollsToSelfRepair,
                provider: container.resolve(DefectUseCaseProvider.self)
            )
        case .repairShopList(let roomId, let defect):
            RepairShopListView(roomId: roomId, defect: defect, provider: container.resolve(EstimateUseCaseProvider.self))
        case .repairHistory(let roomId):
            RepairHistoryView(roomId: roomId, provider: container.resolve(EstimateUseCaseProvider.self))
        case .comparisonHistory:
            ComparisonHistoryView(provider: container.resolve(ComparisonUseCaseProvider.self))
        case .comparisonSelect:
            ComparisonSelectView(provider: container.resolve(ComparisonUseCaseProvider.self))
        case .comparisonResult(let moveInRoomId, let moveOutRoomId, let analysisID):
            ComparisonResultView(
                moveInRoomId: moveInRoomId,
                moveOutRoomId: moveOutRoomId,
                analysisID: analysisID,
                provider: container.resolve(DefectUseCaseProvider.self)
            )
        }
    }
    
    @ViewBuilder
    func myPageView(_ route: NavigationDestination.MyPage) -> some View {
        switch route {
        case .test:
            Text("myPage")
        }
    }
}

//
//  ScanPreviewViewPreviews.swift
//  RoomLog
//
//  Created by 김도연 on 5/14/26.
//

#if DEBUG
import SwiftUI

#Preview("3D 미리보기") {
    NavigationStack {
        ScanPreviewView(preview: true)
    }
    .environment(PathStore())
}

#endif

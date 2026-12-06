//
//  Item.swift
//  iptv-ios
//
//  Created by Eric Cook on 12/6/26.
//

import Foundation
import SwiftData

@Model
final class Item {
    var timestamp: Date
    
    init(timestamp: Date) {
        self.timestamp = timestamp
    }
}

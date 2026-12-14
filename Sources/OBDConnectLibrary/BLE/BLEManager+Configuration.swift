//
//  BLEManager+Configuration.swift
//  OBDConnectLibrary
//
//  Created by OBDConnectLibrary on 2026/01/28.
//  Copyright © 2026 OBDConnectLibrary. All rights reserved.
//
//  对应 Android: BleManage.kt (配置变更方法部分)
//

import Foundation
import CoreBluetooth

// MARK: - Configuration Changes

extension BLEManager {
    
    /// 切换写入特征值配置
    ///
    /// 当用户在 UI 上选择不同的写入特征值时调用。
    /// 读写通道解耦：仅更新 writeType、readWriteCharacteristic 和 writeUUID，不干预读通道配置。
    ///
    /// - Parameters:
    ///   - uuid: 特征值 UUID 字符串
    ///   - typeName: 写入类型名称（"WRITE" 或 "WRITE_WITHOUT_RESPONSE"）
    ///   - status: true=启用该特征值, false=禁用
    public func onChangeBLEWriteInfo(uuid: String, typeName: String, status: Bool) {
        let newWriteType: CBCharacteristicWriteType?
        switch typeName {
        case CharacteristicProperty.write.displayName:
            newWriteType = .withResponse
            logD("\(TAG): onChangeBLEWriteInfo: set writeType to .withResponse")
        case CharacteristicProperty.writeWithoutResponse.displayName:
            newWriteType = .withoutResponse
            logD("\(TAG): onChangeBLEWriteInfo: set writeType to .withoutResponse")
        default:
            newWriteType = nil
            logW("\(TAG): onChangeBLEWriteInfo: unknown typeName '\(typeName)', writeType unchanged")
        }
        
        guard let peripheral = connectedPeripheral else {
            if let wt = newWriteType {
                configStateLock.lock()
                writeType = wt
                configStateLock.unlock()
            }
            return
        }
        
        if status {
            let foundCharacteristic = findCharacteristic(in: peripheral, uuid: uuid)
            configStateLock.lock()
            if let wt = newWriteType {
                writeType = wt
            }
            if let characteristic = foundCharacteristic {
                readWriteCharacteristic = characteristic
                writeUUID = characteristic.uuid
            }
            configStateLock.unlock()
        } else {
            configStateLock.lock()
            if let wt = newWriteType {
                writeType = wt
            }
            readWriteCharacteristic = nil
            writeUUID = nil
            configStateLock.unlock()
        }
    }
    
    /// 切换通知/指示订阅配置
    ///
    /// 在串行后台队列执行：
    /// 1. 读通道单选：开启新订阅前先取消旧特征订阅并等待回调完成
    /// 2. 与后台 RSSI 读取互斥，避免 GATT 通道并发冲突
    /// 3. 读写通道解耦：开启成功后无条件更新 notifyUUID，不再要求与写特征相同
    ///
    /// - Parameters:
    ///   - uuid: 特征值 UUID 字符串
    ///   - typeName: 订阅类型（"NOTIFY" 或 "INDICATE"）
    ///   - status: true=开启订阅, false=取消订阅
    ///   - serviceUUID: 所属服务，用于区分不同服务中的同名特征
    ///   - completion: 主线程返回订阅变更是否成功
    public func onChangeBLEDescriptorInfo(
        uuid: String,
        typeName: String,
        status: Bool,
        serviceUUID: String? = nil,
        completion: ((Bool) -> Void)? = nil
    ) {
        configQueue.async { [weak self] in
            guard let self = self else {
                if let completion = completion {
                    DispatchQueue.main.async { completion(false) }
                }
                return
            }
            
            self.configStateLock.lock()
            self.isDescriptorWriting = true
            self.configStateLock.unlock()
            
            var success = false
            defer {
                self.configStateLock.lock()
                self.isDescriptorWriting = false
                self.configStateLock.unlock()
                
                if let completion = completion {
                    DispatchQueue.main.async { [success] in completion(success) }
                }
            }
            
            // 等待在途 RSSI 读取完成，避免并发操作
            self.waitForRssiReadCompleteSync()
            
            guard self.isConnected, let peripheral = self.connectedPeripheral else {
                logW("\(self.TAG): onChangeBLEDescriptorInfo: peripheral is null or disconnected")
                return
            }
            
            guard let characteristic = self.findCharacteristic(in: peripheral, uuid: uuid, serviceUUID: serviceUUID) else {
                logE("\(self.TAG): onChangeBLEDescriptorInfo: characteristic not found for uuid \(uuid)")
                return
            }

            if status {
                // 先验证用户选择的订阅类型，避免不支持的目标导致旧订阅被关闭。
                guard let property = CharacteristicProperty.fromDisplayName(typeName),
                      property == .notify || property == .indicate,
                      characteristic.properties.contains(property.cbCharacteristicProperties) else {
                    return
                }
                
                // 1. 读通道单选：先串行取消其它已订阅的旧特征
                self.configStateLock.lock()
                let oldCaches = self.subscriptionCaches.filter { !self.matches($0.characteristic, characteristic) }
                let wasAlreadySubscribed = self.subscriptionCaches.contains { self.matches($0.characteristic, characteristic) }
                self.configStateLock.unlock()
                
                for oldCache in oldCaches {
                    guard self.clearExistingSubscription(peripheral: peripheral, characteristic: oldCache.characteristic) else { return }
                }
                
                // 2. 开启目标特征通知并等待 didUpdateNotificationStateFor 回调
                guard self.connectedPeripheral === peripheral else { return }
                let enableSuccess = self.setNotifyValueAndAwait(peripheral: peripheral, characteristic: characteristic, enabled: true)
                guard self.connectedPeripheral === peripheral else { return }
                
                if !enableSuccess {
                    if !wasAlreadySubscribed {
                        peripheral.setNotifyValue(false, for: characteristic)
                        self.configStateLock.lock()
                        if self.notifyUUID == characteristic.uuid {
                            self.notifyUUID = nil
                        }
                        self.configStateLock.unlock()
                    }
                    logE("\(self.TAG): onChangeBLEDescriptorInfo: failed to subscribe \(characteristic.uuid)")
                    return
                }
                
                // 3. 读写通道解耦：无条件更新 notifyUUID，并保持缓存单选一致
                self.configStateLock.lock()
                self.notifyUUID = characteristic.uuid
                self.subscriptionCaches = [SubscriptionCache(characteristic: characteristic, subscriptionType: typeName)]
                self.configStateLock.unlock()
                success = true
                
                logD("\(self.TAG): onChangeBLEDescriptorInfo: subscribed to \(characteristic.uuid) (\(typeName))")
            } else {
                success = self.clearExistingSubscription(peripheral: peripheral, characteristic: characteristic)
            }
        }
    }
    
    private func matches(_ lhs: CBCharacteristic, _ rhs: CBCharacteristic) -> Bool {
        lhs.uuid == rhs.uuid && lhs.service?.uuid == rhs.service?.uuid
    }

    /// 按 UUID 字符串查找特征（大小写不敏感，避免非法 UUID 触发 CBUUID(string:) 异常）
    private func findCharacteristic(in peripheral: CBPeripheral, uuid: String, serviceUUID: String? = nil) -> CBCharacteristic? {
        guard let services = peripheral.services else { return nil }
        for service in services {
            if let serviceUUID = serviceUUID, service.uuid.uuidString.caseInsensitiveCompare(serviceUUID) != .orderedSame {
                continue
            }
            if let char = service.characteristics?.first(where: {
                $0.uuid.uuidString.caseInsensitiveCompare(uuid) == .orderedSame
            }) {
                return char
            }
        }
        return nil
    }
    
    /// 同步等待在途 RSSI 读取完成（仅在后台 configQueue 调用）
    private func waitForRssiReadCompleteSync() {
        let semaphore = DispatchSemaphore(value: 0)
        waitForRssiReadComplete {
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + RSSI_READ_TIMEOUT + 0.5)
    }
    
    /// 写入通知/指示状态并等待 didUpdateNotificationStateFor 回调（仅在后台 configQueue 调用）
    private func setNotifyValueAndAwait(
        peripheral: CBPeripheral,
        characteristic: CBCharacteristic,
        enabled: Bool
    ) -> Bool {
        // CoreBluetooth 幂等优化：若硬件状态已等于目标状态，部分 iOS 版本不会再触发回调
        if characteristic.isNotifying == enabled {
            logD("\(TAG): setNotifyValueAndAwait: \(characteristic.uuid) already isNotifying=\(enabled), skip wait")
            return true
        }
        
        let semaphore = DispatchSemaphore(value: 0)
        notifyWaitLock.lock()
        pendingNotifyUUID = characteristic.uuid
        pendingNotifyExpected = enabled
        pendingNotifySuccess = false
        pendingNotifySemaphore = semaphore
        notifyWaitLock.unlock()
        
        peripheral.setNotifyValue(enabled, for: characteristic)
        
        let waitResult = semaphore.wait(timeout: .now() + DESCRIPTOR_WRITE_TIMEOUT)
        
        notifyWaitLock.lock()
        let succeeded = (waitResult == .success) && pendingNotifySuccess
        if pendingNotifySemaphore === semaphore {
            pendingNotifyUUID = nil
            pendingNotifySemaphore = nil
            pendingNotifySuccess = false
        }
        notifyWaitLock.unlock()
        
        if !succeeded {
            let reason = waitResult == .timedOut ? "timeout" : "error/cancelled"
            logE("\(TAG): setNotifyValueAndAwait failed (\(reason)) for \(characteristic.uuid), enabled=\(enabled)")
        }
        return succeeded
    }
    
    /// 清除现有订阅
    ///
    /// 取消指定特征值的通知/指示订阅，等待回调完成后移除缓存并清空对应 notifyUUID。
    ///
    /// - Parameters:
    ///   - peripheral: 当前连接的蓝牙外设
    ///   - characteristic: 要取消订阅的特征
    private func clearExistingSubscription(peripheral: CBPeripheral, characteristic: CBCharacteristic) -> Bool {
        guard setNotifyValueAndAwait(peripheral: peripheral, characteristic: characteristic, enabled: false),
              connectedPeripheral === peripheral else { return false }
        
        configStateLock.lock()
        subscriptionCaches.removeAll { matches($0.characteristic, characteristic) }
        notifyUUID = subscriptionCaches.first?.characteristic.uuid
        configStateLock.unlock()
        
        logD("\(TAG): clearExistingSubscription: disabled notifications for \(characteristic.uuid)")
        return true
    }
}

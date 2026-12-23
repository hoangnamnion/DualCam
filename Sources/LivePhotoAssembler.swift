import AVFoundation
import CoreGraphics
import ImageIO
import MobileCoreServices
import Photos
import UIKit
import UniformTypeIdentifiers

enum LivePhotoAssembler {
    private static let keyContentIdentifier = "com.apple.quicktime.content.identifier"
    private static let keyStillImageTime = "com.apple.quicktime.still-image-time"
    private static let keySpaceQuickTimeMetadata = "mdta"

    /// Writes a JPEG with the Apple Live Photo asset identifier metadata.
    static func writePairedJPEG(cgImage: CGImage, assetIdentifier: String, to url: URL) -> Bool {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            return false
        }

        let makerApple: [String: Any] = ["17": assetIdentifier]
        let properties: [CFString: Any] = [
            kCGImagePropertyMakerAppleDictionary: makerApple,
            kCGImageDestinationLossyCompressionQuality: 0.92,
        ]

        CGImageDestinationAddImage(dest, cgImage, properties as CFDictionary)
        return CGImageDestinationFinalize(dest)
    }

    /// Creates metadata items for the paired Live Photo QuickTime movie.
    static func makeContentIdentifierMetadata(assetIdentifier: String) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.key = keyContentIdentifier as NSString
        item.keySpace = AVMetadataKeySpace(rawValue: keySpaceQuickTimeMetadata)
        item.value = assetIdentifier as NSString
        item.dataType = kCMMetadataBaseDataType_UTF8 as String
        return item
    }

    /// Creates a metadata input & adaptor for the `still-image-time` track required by Photos.
    static func makeStillImageTimeMetadataAdaptor() -> (AVAssetWriterInput, AVAssetWriterInputMetadataAdaptor)? {
        let spec: [String: Any] = [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String: "\(keySpaceQuickTimeMetadata)/\(keyStillImageTime)",
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String: kCMMetadataBaseDataType_SInt8 as String,
        ]

        var desc: CMFormatDescription?
        let status = CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: kCFAllocatorDefault,
            metadataType: kCMMetadataFormatType_Boxed,
            metadataSpecifications: [spec] as CFArray,
            formatDescriptionOut: &desc
        )
        guard status == noErr, let formatDesc = desc else { return nil }

        let input = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: formatDesc)
        input.expectsMediaDataInRealTime = true
        let adaptor = AVAssetWriterInputMetadataAdaptor(assetWriterInput: input)
        return (input, adaptor)
    }

    /// Appends the `still-image-time` marker at the given time range.
    static func appendStillImageTime(to adaptor: AVAssetWriterInputMetadataAdaptor, at time: CMTime) {
        let item = AVMutableMetadataItem()
        item.key = keyStillImageTime as NSString
        item.keySpace = AVMetadataKeySpace(rawValue: keySpaceQuickTimeMetadata)
        item.value = NSNumber(value: 0)
        item.dataType = kCMMetadataBaseDataType_SInt8 as String

        let range = CMTimeRange(start: time, duration: CMTime(value: 1, timescale: 30))
        let group = AVTimedMetadataGroup(items: [item], timeRange: range)
        adaptor.append(group)
    }

    /// Saves the paired JPEG and MOV as a single Apple Live Photo in the Photos library.
    static func saveLivePhoto(photoURL: URL, videoURL: URL, completion: @escaping (Bool) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                completion(false)
                return
            }

            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, fileURL: photoURL, options: nil)
                request.addResource(with: .pairedVideo, fileURL: videoURL, options: nil)
            }) { success, _ in
                try? FileManager.default.removeItem(at: photoURL)
                try? FileManager.default.removeItem(at: videoURL)
                completion(success)
            }
        }
    }
}

import Foundation

public enum ImpulseEnvelope {
    public struct Column: Equatable, Hashable, Sendable {
        public let startMS: Double
        public let endMS: Double
        public let low: Float
        public let high: Float

        public init(startMS: Double, endMS: Double, low: Float, high: Float) {
            self.startMS = startMS
            self.endMS = endMS
            self.low = low
            self.high = high
        }
    }

    private static let maxColumns = 4096

    public static func reduce(
        samples: [Float],
        rate: Double,
        origin: Int,
        columns: Int
    ) -> [Column] {
        let count = samples.count
        guard count > 0,
              samples.indices.contains(origin),
              columns > 0,
              rate.isFinite,
              rate > 0
        else {
            return []
        }

        let minMS = (Double(-origin) * 1000.0) / rate
        let maxMS = (Double(count - origin) * 1000.0) / rate
        guard minMS.isFinite, maxMS.isFinite else {
            return []
        }

        let columnCount = min(min(columns, count), maxColumns)
        let quotient = count / columnCount
        let remainder = count % columnCount

        return samples.withUnsafeBufferPointer { (buffer) -> [Column] in
            guard let base = buffer.baseAddress else {
                return []
            }

            var result: [Column] = []
            result.reserveCapacity(columnCount)

            var start = 0
            var startMS = minMS

            for columnIndex in 0..<columnCount {
                let nextColumn = columnIndex + 1
                let end = nextColumn * quotient + (nextColumn * remainder) / columnCount

                let first = base[start]
                guard first.isFinite else {
                    return []
                }

                var low = first
                var high = first
                var sampleIndex = start + 1
                while sampleIndex < end {
                    let sample = base[sampleIndex]
                    guard sample.isFinite else {
                        return []
                    }
                    if sample < low {
                        low = sample
                    } else if sample > high {
                        high = sample
                    }
                    sampleIndex += 1
                }

                let endMS = (Double(end - origin) * 1000.0) / rate
                result.append(Column(startMS: startMS, endMS: endMS, low: low, high: high))

                start = end
                startMS = endMS
            }

            return result
        }
    }
}
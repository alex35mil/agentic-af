// Ported from original/src/xychart/types.ts
import Foundation

// MARK: - Parsed types

enum XYSeriesType: String, Sendable {
    case bar
    case line
}

struct XYAxis: Sendable {
    var title: String?
    var categories: [String]?
    var range: (min: Double, max: Double)?

    init(title: String? = nil, categories: [String]? = nil, range: (min: Double, max: Double)? = nil) {
        self.title = title
        self.categories = categories
        self.range = range
    }
}

struct XYChartSeries: Sendable {
    var type: XYSeriesType
    var data: [Double]

    init(type: XYSeriesType, data: [Double]) {
        self.type = type
        self.data = data
    }
}

struct XYChart: Sendable {
    var title: String?
    var horizontal: Bool
    var xAxis: XYAxis
    var yAxis: XYAxis
    var series: [XYChartSeries]

    init(title: String? = nil, horizontal: Bool = false, xAxis: XYAxis = XYAxis(), yAxis: XYAxis = XYAxis(), series: [XYChartSeries] = []) {
        self.title = title
        self.horizontal = horizontal
        self.xAxis = xAxis
        self.yAxis = yAxis
        self.series = series
    }
}

// MARK: - Positioned types (ready for SVG rendering)

struct PositionedXYChart: Sendable {
    var width: Double
    var height: Double
    var horizontal: Bool
    var title: PositionedTitle?
    var xAxis: PositionedXYAxis
    var yAxis: PositionedXYAxis
    var plotArea: XYPlotArea
    var bars: [PositionedBar]
    var lines: [PositionedLine]
    var gridLines: [XYGridLine]
    var legend: [XYLegendItem]

    init(
        width: Double, height: Double, horizontal: Bool = false,
        title: PositionedTitle? = nil,
        xAxis: PositionedXYAxis, yAxis: PositionedXYAxis,
        plotArea: XYPlotArea,
        bars: [PositionedBar], lines: [PositionedLine],
        gridLines: [XYGridLine], legend: [XYLegendItem]
    ) {
        self.width = width
        self.height = height
        self.horizontal = horizontal
        self.title = title
        self.xAxis = xAxis
        self.yAxis = yAxis
        self.plotArea = plotArea
        self.bars = bars
        self.lines = lines
        self.gridLines = gridLines
        self.legend = legend
    }

    /// An empty XY chart with no data.
    static let empty = PositionedXYChart(
        width: 0, height: 0,
        xAxis: PositionedXYAxis(ticks: [], line: AxisLine(x1: 0, y1: 0, x2: 0, y2: 0)),
        yAxis: PositionedXYAxis(ticks: [], line: AxisLine(x1: 0, y1: 0, x2: 0, y2: 0)),
        plotArea: XYPlotArea(x: 0, y: 0, width: 0, height: 0),
        bars: [], lines: [], gridLines: [], legend: []
    )
}

struct PositionedTitle: Sendable {
    var text: String
    var x: Double
    var y: Double
}

struct PositionedXYAxis: Sendable {
    var title: AxisTitle?
    var ticks: [XYAxisTick]
    var line: AxisLine

    init(title: AxisTitle? = nil, ticks: [XYAxisTick], line: AxisLine) {
        self.title = title
        self.ticks = ticks
        self.line = line
    }
}

struct AxisTitle: Sendable {
    var text: String
    var x: Double
    var y: Double
    var rotate: Double?
}

struct AxisLine: Sendable {
    var x1: Double
    var y1: Double
    var x2: Double
    var y2: Double
}

struct XYAxisTick: Sendable {
    var label: String
    var x: Double
    var y: Double
    var tx: Double
    var ty: Double
    var labelX: Double
    var labelY: Double
    var textAnchor: String // "start", "middle", "end"
}

struct XYPlotArea: Sendable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
}

struct PositionedBar: Sendable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    var value: Double
    var label: String?
    var seriesIndex: Int
    var colorIndex: Int
}

struct PositionedLine: Sendable {
    var points: [LinePoint]
    var seriesIndex: Int
    var colorIndex: Int
}

struct LinePoint: Sendable {
    var x: Double
    var y: Double
    var value: Double
    var label: String?
}

struct XYGridLine: Sendable {
    var x1: Double
    var y1: Double
    var x2: Double
    var y2: Double
}

struct XYLegendItem: Sendable {
    var label: String
    var x: Double
    var y: Double
    var type: XYSeriesType
    var seriesIndex: Int
    var colorIndex: Int
}

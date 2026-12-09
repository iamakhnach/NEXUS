import Foundation

/// Стартовый набор из семи тем.
public enum BuiltInThemes {
    public static let graphite = Theme(
        id: "builtin.graphite", name: "Графитовая", isBuiltIn: true, isDark: true,
        background: "#1E1F23", backgroundSecondary: "#232428", card: "#292A2F", border: "#34353B",
        text: "#ECECEE", textSecondary: "#9A9BA2", accent: "#5B8DEF", selection: "#2C3B5C",
        error: "#F0605D", warning: "#E9B44C", success: "#4CC38A",
        chart: ["#5B8DEF", "#4CC38A", "#E9B44C", "#F0605D", "#A78BFA", "#38BDF8"])

    public static let midnightBlue = Theme(
        id: "builtin.midnight", name: "Midnight Blue", isBuiltIn: true, isDark: true,
        background: "#0B1426", backgroundSecondary: "#101C33", card: "#15233F", border: "#22345A",
        text: "#E6ECF8", textSecondary: "#8EA0C4", accent: "#4C9AFF", selection: "#1E3B6B",
        error: "#FF6B6B", warning: "#FFC145", success: "#3DD6A0",
        chart: ["#4C9AFF", "#3DD6A0", "#FFC145", "#FF6B6B", "#B794F6", "#4FD1E8"])

    public static let emerald = Theme(
        id: "builtin.emerald", name: "Emerald", isBuiltIn: true, isDark: true,
        background: "#0D1B16", backgroundSecondary: "#12251E", card: "#173028", border: "#24463A",
        text: "#E4F3EC", textSecondary: "#8FB5A5", accent: "#2ECC8F", selection: "#1C5A43",
        error: "#F27272", warning: "#E6B94A", success: "#2ECC8F",
        chart: ["#2ECC8F", "#4FC3F7", "#E6B94A", "#F27272", "#B39DDB", "#80CBC4"])

    public static let purpleNight = Theme(
        id: "builtin.purple", name: "Purple Night", isBuiltIn: true, isDark: true,
        background: "#150F26", backgroundSecondary: "#1D1535", card: "#261C45", border: "#3A2D66",
        text: "#EEE8FB", textSecondary: "#A99BD0", accent: "#9B6BFF", selection: "#45308A",
        error: "#FF6F91", warning: "#FFC857", success: "#5ED6A6",
        chart: ["#9B6BFF", "#5ED6A6", "#FFC857", "#FF6F91", "#6BB6FF", "#F78FE0"])

    public static let cyberpunk = Theme(
        id: "builtin.cyberpunk", name: "Cyberpunk", isBuiltIn: true, isDark: true,
        background: "#0A0A12", backgroundSecondary: "#11111F", card: "#181830", border: "#2A2A52",
        text: "#F2F2FF", textSecondary: "#8E8EC0", accent: "#FF2E97", selection: "#5A1B45",
        error: "#FF3D5A", warning: "#FFE600", success: "#00F5A0",
        chart: ["#FF2E97", "#00E5FF", "#FFE600", "#00F5A0", "#9D4EDD", "#FF7A00"])

    /// «Матрица»: чёрный фон и зелёное «цифровое» свечение; красный оставлен для ошибок, чтобы они не терялись среди зелёного.
    public static let matrix = Theme(
        id: "builtin.matrix", name: "Матрица", isBuiltIn: true, isDark: true,
        background: "#000A02", backgroundSecondary: "#00130A", card: "#021A0C", border: "#0B4A1E",
        text: "#B8FFC9", textSecondary: "#43B466", accent: "#00FF41", selection: "#0B3D1A",
        error: "#FF4D4D", warning: "#D7FF3A", success: "#00E676",
        chart: ["#00FF41", "#7CFF6B", "#00C853", "#D7FF3A", "#00E5C3", "#1FA84F"])

    public static let light = Theme(
        id: "builtin.light", name: "Светлая", isBuiltIn: true, isDark: false,
        background: "#F9FAFB", backgroundSecondary: "#F3F4F6", card: "#FFFFFF", border: "#E3E5EA",
        text: "#1B1D22", textSecondary: "#666B76", accent: "#2F6FED", selection: "#E1EBFF",
        error: "#D9363E", warning: "#B7791F", success: "#1E9E62",
        chart: ["#2F6FED", "#1E9E62", "#B7791F", "#D9363E", "#7C4DFF", "#0891B2"])

    public static let oled = Theme(
        id: "builtin.oled", name: "OLED Black", isBuiltIn: true, isDark: true,
        background: "#000000", backgroundSecondary: "#0A0A0A", card: "#121212", border: "#262626",
        text: "#F2F2F2", textSecondary: "#8A8A8A", accent: "#4DA3FF", selection: "#12304F",
        error: "#FF5C5C", warning: "#FFC24D", success: "#46D69A",
        chart: ["#4DA3FF", "#46D69A", "#FFC24D", "#FF5C5C", "#B48CFF", "#4DD8E8"])

    /// Тема по умолчанию: пока пользователь не выбрал другую, а также после удаления выбранной.
    public static let standard = light

    public static let all: [Theme] = [
        graphite, midnightBlue, emerald, purpleNight, cyberpunk, matrix, light, oled
    ]
}

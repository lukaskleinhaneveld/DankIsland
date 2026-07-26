import QtQuick
import qs.Common
import qs.Modules.Plugins
import qs.Widgets

PluginSettings {
    id: root
    pluginId: "dankIsland"

    StyledText {
        width: parent.width
        text: "Dank Island"
        font.pixelSize: Theme.fontSizeLarge
        font.weight: Font.Bold
        color: Theme.surfaceText
    }

    StyledText {
        width: parent.width
        text: "A Dynamic Island-style desktop widget with a clock and media controls. Click the pill to expand or collapse it."
        font.pixelSize: Theme.fontSizeSmall
        color: Theme.surfaceVariantText
        wrapMode: Text.WordWrap
    }

    ColorSetting {
        settingKey: "accentColor"
        label: "Accent Color"
        description: "Highlight color for the activity dot and controls"
        defaultValue: Theme.primary
    }

    SliderSetting {
        settingKey: "backgroundOpacity"
        label: "Background Opacity"
        defaultValue: 90
        minimum: 30
        maximum: 100
        unit: "%"
    }

    SliderSetting {
        settingKey: "autoCollapseSeconds"
        label: "Auto-collapse After"
        description: "Seconds of inactivity before the island shrinks back down"
        defaultValue: 4
        minimum: 1
        maximum: 30
        unit: "s"
    }

    ToggleSetting {
        settingKey: "showSeconds"
        label: "Show Seconds"
        description: "Display seconds in the clock"
        defaultValue: false
    }

    ToggleSetting {
        settingKey: "notificationsEnabled"
        label: "Show Notification Previews"
        description: "Pop the island open when a new notification arrives"
        defaultValue: true
    }
}

import QtQuick
import QtQuick.Controls
import "../../ui"
import "../../ui/Theme.js" as Theme
import "./BeeperFormat.js" as Format

Button {
  id: root
  objectName: "beeperMessageLink"
  required property var link
  property var beeperData: null
  property bool renderEnabled: true
  property var failedSources: []
  readonly property string imageUrl: [link.img, link.poster].find(url => url && !failedSources.includes(url)) || ""
  readonly property string pageUrl: !imageUrl && link.page && !failedSources.includes(link.page) ? link.page : ""
  readonly property bool beeperAsset: /^(local)?mxc:\/\//i.test(imageUrl)
  readonly property string lookupUrl: beeperAsset ? imageUrl : pageUrl
  readonly property bool hasThumbnail: !!(imageUrl || poster?.img || (link.video && pageUrl && !poster))
  property string requestedUrl: ""
  property var resolved: null
  readonly property var poster: lookupUrl && resolved?.url === lookupUrl ? resolved : null
  readonly property string displayTitle: poster?.title && (link.title === link.site || link.title === "Vidéo " + link.site) ? poster.title : link.title
  readonly property string summary: link.summary || poster?.summary || ""
  function resolvePoster() {
    const url = lookupUrl;
    if (!renderEnabled || !beeperData || !url || requestedUrl === url || poster) return;
    requestedUrl = url;
    const asset = beeperAsset;
    beeperData.request(asset ? "download" : "linkPoster", {url: url}, (result, error) => {
      if (requestedUrl !== url || lookupUrl !== url) return;
      requestedUrl = "";
      if (error?.code === "busy") { retry.restart(); return; }
      const img = asset ? result?.srcURL : result?.img;
      if (error || !result || (asset && !img)) { failedSources = failedSources.concat([url]); return; }
      resolved = {url: url, img: img || "", title: result.title || "", summary: result.summary || "", video: !!result.video};
    }, true);
  }
  Timer { id: retry; interval: 750; onTriggered: root.resolvePoster() }
  onLookupUrlChanged: { requestedUrl = ""; Qt.callLater(resolvePoster); }
  onRenderEnabledChanged: if (renderEnabled) {
    if (failedSources.length) {
      failedSources = [];
      resolved = null;
    }
    Qt.callLater(resolvePoster);
  }
  onBeeperDataChanged: Qt.callLater(resolvePoster)
  Component.onCompleted: Qt.callLater(resolvePoster)
  property bool outgoing: false
  property real textScale: 1
  property color accent: Theme.sideApplications
  property string searchQuery: ""
  readonly property bool searchMatch: Format.searchTextRanges(link.url + " " + link.title, searchQuery).length > 0
  readonly property color textColor: outgoing ? Theme.background : Theme.foreground
  signal openRequested(string url)
  signal copyRequested(string url)
  implicitWidth: 380 * Math.min(textScale, 1.3)
  implicitHeight: preview.height + footer.height + topPadding + bottomPadding
  focusPolicy: Qt.TabFocus
  padding: 10
  Accessible.name: displayTitle + " · " + link.address
  onClicked: root.openRequested(link.url)
  background: Rectangle {
    radius: 12
    color: root.outgoing ? Qt.alpha(Theme.background, root.down ? 0.16 : root.hovered ? 0.12 : 0.07) : root.down ? Theme.surfaceSelected : root.hovered ? Theme.surfaceRaised : Qt.alpha(root.accent, 0.08)
    border.width: root.searchMatch ? 2 : 1
    border.color: root.searchMatch ? Theme.yellow : Qt.alpha(root.outgoing ? Theme.background : root.accent, root.activeFocus ? 0.6 : 0.16)
  }
  contentItem: Item {
    Rectangle {
      id: preview
      width: parent.width
      height: root.hasThumbnail ? width * 9 / 16 : 0
      visible: root.hasThumbnail
      color: Theme.background
      Image {
        objectName: "beeperLinkThumbnail"
        anchors.fill: parent
        source: root.renderEnabled ? (root.lookupUrl ? root.poster?.img || "" : root.imageUrl) : ""
        fillMode: root.link.site === "YouTube" ? Image.PreserveAspectCrop : Image.PreserveAspectFit
        sourceSize: Qt.size(800, 800)
        clip: true
        asynchronous: true
        onStatusChanged: if (status === Image.Error && source.toString()) {
          if (root.poster && !root.beeperAsset)
            root.resolved = Object.assign({}, root.poster, {img: ""});
          else root.failedSources = root.failedSources.concat([root.lookupUrl || root.imageUrl]);
        }
      }
      Rectangle {
        anchors.centerIn: parent
        visible: root.link.video || !!root.poster?.video
        width: 48; height: 36; radius: 10
        color: Qt.rgba(0, 0, 0, 0.68)
        Icon { anchors.centerIn: parent; name: "play"; size: 22; color: "white" }
      }
    }
    Item {
      id: footer
      width: parent.width
      y: preview.height
      height: Math.max(72 * root.textScale - root.topPadding - root.bottomPadding, labels.implicitHeight)
      Rectangle {
        id: badge
        anchors {
          left: parent.left
          verticalCenter: parent.verticalCenter
        }
        visible: !root.hasThumbnail
        width: Math.min(40 * root.textScale, root.availableWidth * 0.25)
        height: width
        radius: 10 * root.textScale
        color: Qt.alpha(root.accent, 0.2)
        Icon {
          anchors.centerIn: parent
          size: Math.min(22 * root.textScale, badge.width * 0.65)
          name: root.link.video ? "play" : "globe"
          color: root.textColor
        }
      }
      Column {
        id: labels
        anchors {
          left: root.hasThumbnail ? parent.left : badge.right
          right: external.left
          verticalCenter: parent.verticalCenter
          leftMargin: root.hasThumbnail ? 0 : 12
          rightMargin: 10
        }
        spacing: 3
        Text {
          objectName: "beeperLinkTitle"
          width: parent.width
          text: root.displayTitle
          textFormat: Text.PlainText
          color: root.textColor
          wrapMode: Text.Wrap
          maximumLineCount: 2
          elide: Text.ElideRight
          font {
            family: "Ubuntu Nerd Font"
            pixelSize: Theme.beeperFont.control * root.textScale
            weight: Font.DemiBold
          }
        }
        Text {
          objectName: "beeperLinkSummary"
          visible: !!text
          width: parent.width
          text: root.summary
          textFormat: Text.PlainText
          color: root.textColor
          wrapMode: Text.Wrap
          maximumLineCount: 2
          elide: Text.ElideRight
          font { family: "Ubuntu Nerd Font"; pixelSize: Theme.beeperFont.caption * root.textScale }
        }
        Text {
          objectName: "beeperLinkAddress"
          width: parent.width
          text: root.link.address === root.link.title ? "Ouvrir le lien" : root.link.address
          textFormat: Text.PlainText
          color: root.outgoing ? Qt.alpha(Theme.background, 0.7) : Theme.secondary
          elide: Text.ElideRight
          font {
            family: "Ubuntu Nerd Font"
            pixelSize: Theme.beeperFont.caption * root.textScale
          }
        }
      }
      Icon {
        id: external
        anchors {
          right: parent.right
          verticalCenter: parent.verticalCenter
        }
        name: "external-link"
        size: 16 * root.textScale
        color: Qt.alpha(root.textColor, root.hovered ? 1 : 0.55)
      }
    }
  }
  HoverHandler {
    cursorShape: Qt.PointingHandCursor
  }
  ToolTip {
    visible: root.hovered
    delay: 500
    text: root.link.url
    contentItem: Text {
      text: root.link.url
      textFormat: Text.PlainText
      color: Theme.foreground
      font.pixelSize: Theme.beeperFont.caption
    }
    background: Rectangle {
      radius: 8
      color: Theme.surfaceRaised
    }
  }
  TapHandler {
    acceptedButtons: Qt.RightButton
    onTapped: linkMenu.popup()
  }
  Menu {
    id: linkMenu
    objectName: "beeperLinkMenu"
    MenuItem {
      text: "Ouvrir le lien"
      onTriggered: root.openRequested(root.link.url)
    }
    MenuItem {
      objectName: "beeperLinkCopy"
      text: "Copier le lien"
      onTriggered: root.copyRequested(root.link.url)
    }
  }
}

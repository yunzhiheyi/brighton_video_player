/// Host-provided Feed copy. Rebuild the view with localized values when the
/// application's locale changes; omitted fields keep the Chinese defaults.
class BrightonFeedStrings {
  const BrightonFeedStrings({
    this.releaseFailed = '播放器释放失败，请重新进入',
    this.empty = '暂无视频，下拉刷新',
    this.refreshFailed = '加载失败，点击重试',
    this.playbackFailed = '播放失败，点击重试',
    this.pageFailed = '下一页加载失败，点击重试',
    this.checking = '正在检查新视频',
    this.loadingNext = '正在加载下一页',
    this.noMore = '暂时没有更多视频',
    this.checkForMore = '上滑检查新视频',
    this.buffering = '视频缓冲中',
    this.preparing = '正在准备画面',
    this.loadingLabel = '视频加载中',
  });

  final String releaseFailed, empty, refreshFailed, playbackFailed, pageFailed;
  final String checking, loadingNext, noMore, checkForMore;
  final String buffering, preparing, loadingLabel;
}

import { staLoop } from '../controller/StaLoop';

@Entry
@Component
struct Index {
  @StorageLink('systemRunning') running: boolean = false;
  @StorageLink('systemTarget') target: string = '';
  @StorageLink('systemStatus') status: string = '等待 HDC 启动命令';

  build() {
    Scroll() {
      Column({ space: 6 }) {
        Text('WLAN 系统重连').fontSize(18)
        if (this.target) { Text(this.target).fontSize(15) }
        Text(this.status).fontSize(14).textAlign(TextAlign.Center)
        if (this.running) {
          Button('停止').onClick(() => { staLoop.stop('手动停止'); })
        }
      }.width('88%').padding({ top: 12, bottom: 12 })
    }.width('100%').height('100%')
  }
}

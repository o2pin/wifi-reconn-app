import { staLoop } from '../controller/StaLoop';

@Entry
@Component
struct Index {
  @StorageLink('systemInterval') interval: string = '5';
  @StorageLink('systemRunning') running: boolean = false;
  @StorageLink('systemTarget') target: string = '';
  @StorageLink('systemStatus') status: string = '请先连接目标 Wi-Fi';

  build() {
    Scroll() {
      Column({ space: 6 }) {
        Text('WLAN 系统重连').fontSize(18)
        if (this.target) { Text(this.target).fontSize(15) }
        Text(this.status).fontSize(14).textAlign(TextAlign.Center)
        Text('重连间隔（秒）').fontSize(14)
        TextInput({ text: this.interval }).type(InputType.Number).enabled(!this.running)
          .onChange((value: string) => { this.interval = value; })
        if (this.running) {
          Button('停止').onClick(() => { staLoop.stop('手动停止'); })
        } else {
          Button('开始').onClick(() => { staLoop.start(Number(this.interval)); })
        }
      }.width('88%').padding({ top: 12, bottom: 12 })
    }.width('100%').height('100%')
  }
}

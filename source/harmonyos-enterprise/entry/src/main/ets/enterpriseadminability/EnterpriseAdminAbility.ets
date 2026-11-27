import { EnterpriseAdminExtensionAbility } from '@kit.MDMKit';

export default class EnterpriseAdminAbility extends EnterpriseAdminExtensionAbility {
  onAdminEnabled(): void {
    console.info('企业 Wi-Fi 管理已激活');
  }

  onAdminDisabled(): void {
    console.info('企业 Wi-Fi 管理已解除');
  }
}

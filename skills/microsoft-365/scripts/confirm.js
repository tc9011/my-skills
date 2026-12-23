ObjC.import('Foundation')
function run() {
  const data = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile
  const text = ObjC.unwrap($.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding))
  const action = JSON.parse(text).proposal.action
  const labels = {draft:'保存到草稿箱', send:'发送邮件', reply:'回复邮件', forward:'转发原邮件及附件', createMeeting:'创建会议并邀请', updateMeeting:'修改会议并通知参会人'}
  const app = Application.currentApplication()
  app.includeStandardAdditions = true
  const choice = app.displayDialog(text, {withTitle:'Microsoft 365 · 核对后确认', buttons:['取消',labels[action]],defaultButton:'取消',cancelButton:'取消',givingUpAfter:90})
  return !choice.gaveUp && choice.buttonReturned === labels[action] ? 'APPROVE' : 'CANCEL'
}

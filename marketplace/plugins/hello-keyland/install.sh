#!/bin/sh
# install 钩子：申请 / 续期的步骤。回 {"steps":[…]}，step 的 kind：
#   open 打开网页 / input 要人贴值 / copy 从库里取值填表 / run 跑命令 / note 就一句话
echo '{"steps":[{"kind":"note","label":"这是模版的 install 钩子 —— 换成你的真步骤"},{"kind":"open","url":"https://example.com/tokens","label":"去网页上拿 token"},{"kind":"input","label":"把新值贴回来（printf %s \"新值\" | keyland set NAME --stdin）"}]}'

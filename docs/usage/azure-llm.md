# 用 Azure 作为文本模型

> 文档类型：用户指南 · 状态：当前有效 · 最后校验：2026-12-22 · 对应版本：v3.4.2 之后的版本

[返回 README](../../README.md)

Type4Me 不内置 Azure 文本模型服务商，这是维护者的决定：云平台统一通过 **自定义 (OpenAI 兼容)** 接入。本文适用于 Mac 版和 iPhone 版，只涉及文本模型，不涉及语音识别里的 Azure MAI。

## 填写方法

先在 Azure 门户或 Microsoft Foundry 创建资源并部署一个支持 Chat Completions 的模型，然后打开 Mac 版的「设置 → 模型」或 iPhone 版的「设置 › 处理模型」，服务商选「自定义 (OpenAI 兼容)」：

| 字段 | 填什么 |
| --- | --- |
| API Key | 该 Azure 资源的密钥 |
| 模型 | **部署名称**，不是模型名称 |
| Base URL（iPhone 上叫「接口地址」） | 资源的 v1 地址，见下文 |
| 推理强度 | 先保持「不指定（服务默认）」，见下文 |

填好后点「测试连接」，通过后保存。

## 地址格式

使用 v1 接口，把 `<resource>` 换成你的资源名，以下两种都可以：

```text
https://<resource>.openai.azure.com/openai/v1
https://<resource>.services.ai.azure.com/openai/v1
```

- 必须包含 `/openai/v1`，但不要加 `/chat/completions`，Type4Me 会自动补上。
- 末尾多一个 `/` 没关系，会自动去掉。Mac 版 v3.4.2 及更早版本不会处理，请手动删掉。
- 不要填带 `/deployments/` 或 `?api-version=` 的旧版地址。

## 模型填部署名称

部署名称是你部署模型时自己起的名字，可以和模型名称不同。例如把 `gpt-5.1` 部署为 `my-polish`，这里就填 `my-polish`。

Mac 版的刷新按钮可能列出模型名称，而不是你的部署名称，请以 Azure 里显示的部署名称为准。

## 推理强度怎么选

推理强度要看部署背后的模型，而不是部署名称：

| 模型 | 建议 |
| --- | --- |
| 非推理模型，如 GPT-4o、GPT-4.1 | 保持「不指定」。选其他任何一项（包括「关闭」）都会发送 `reasoning_effort`，请求可能失败 |
| GPT-5.1 | 保持「不指定」，默认就是不推理；需要推理时选「低」或更高，不支持「最低」 |
| GPT-5.1 之前的推理模型，如 GPT-5、o 系列 | 默认是「中」，想更快可选「低」。不支持「关闭」；「最低」只有部分模型支持 |
| 其他模型 | 先用「不指定」，再按该模型文档调整 |

润色、翻译这类任务通常不需要高强度推理，强度越高，等待越久，消耗的 token 也越多。

## 常见报错

| 现象 | 检查 |
| --- | --- |
| 401 | API Key 是否属于这个资源 |
| 404 | 地址是否包含 `/openai/v1`，模型是否填了部署名称 |
| 400，提到 `reasoning_effort` | 该模型不支持所选强度，改回「不指定」 |

## 参考

- [Azure OpenAI v1 API](https://learn.microsoft.com/zh-cn/azure/foundry/openai/api-version-lifecycle)
- [推理强度取值说明](https://learn.microsoft.com/en-us/javascript/api/@azure/ai-projects/reasoningeffort?view=azure-node-latest)

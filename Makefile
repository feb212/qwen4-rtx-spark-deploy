# =====================================================================
# qwen4-rtx-spark-deploy —— 统一入口
#   make test    跑全部自检（PS 档位表 + 参数生成 + profile 校验 + DSH yaml）
#   make lint    语法与编码检查（bash -n + BOM/CRLF 检查）
#   make serve   起 llama-server（读 .env / 自动档位）
#   make help    列出全部目标
#
# Windows 上需要 pwsh（PowerShell 7）。install.ps1 本身 #Requires -Version 7.0，
# 只有 Windows PowerShell 5.1 的机器请先装 pwsh：winget install Microsoft.PowerShell
# =====================================================================

# 显式指定前缀而不是用 TAB：Windows 上的编辑器很容易把 TAB 展开成空格，
# 一旦展开整个 Makefile 就报 "missing separator"，用可见字符前缀更抗造。
.RECIPEPREFIX := >
.DEFAULT_GOAL := help
SHELL := /bin/bash

POWERSHELL ?= pwsh
BASH       ?= bash
PORT       ?= 9931

.PHONY: help test lint encode tiers install serve stop bench health dsh finetune export clean

help:
	@echo qwen4-rtx-spark-deploy
	@echo.
	@echo   make test      全部自检（改过 lib/ 或 tools/ 必跑）
	@echo   make lint      bash -n 语法检查 + 编码检查（UTF-8 无 BOM / LF）
	@echo   make encode    修编码：把 .ps1/.sh 统一成 UTF-8 无 BOM + LF
	@echo   make tiers     打印各显存预算下的档位矩阵
	@echo   make install   一键部署（Windows 原生 llama.cpp 为默认底座）
	@echo   make serve     启动推理服务    make stop 停止
	@echo   make bench     跑吞吐基准
	@echo   make health    健康检查（/health 加日志扫描）
	@echo   make dsh       安装并配置 DeepSeek Harness
	@echo   make finetune  WSL2 内 Unsloth 微调实验（64GB 上未验证，会先红字警告）
	@echo   make export    把微调结果导出成 GGUF
	@echo   make clean     清理临时产物（不动权重和引擎）

# ---------------- 质量门 ----------------
test:
> $(POWERSHELL) -NoProfile -ExecutionPolicy Bypass -File tools/selftest.ps1

lint:
> @fail=0; for f in install.sh scripts/*.sh; do \
>   if ! $(BASH) -n "$$f"; then echo "SYNTAX FAIL: $$f"; fail=1; fi; \
> done; \
> $(POWERSHELL) -NoProfile -ExecutionPolicy Bypass -File tools/fix-encoding.ps1 -Check || fail=1; \
> if [ $$fail -ne 0 ]; then echo "lint 未通过"; exit 1; fi; \
> echo "lint 通过"

encode:
> $(POWERSHELL) -NoProfile -ExecutionPolicy Bypass -File tools/fix-encoding.ps1

tiers:
> $(BASH) scripts/05-autotune.sh --tier-matrix

# ---------------- 部署与运行 ----------------
install:
> $(POWERSHELL) -NoProfile -ExecutionPolicy Bypass -File install.ps1

serve:
> $(BASH) scripts/03-serve.sh

stop:
> $(POWERSHELL) -NoProfile -ExecutionPolicy Bypass -Command "$$p=$(PORT); Get-CimInstance Win32_Process -Filter \"Name='llama-server.exe'\" | Where-Object { $$_.CommandLine -match ('--port\s+' + $$p) } | ForEach-Object { Stop-Process -Id $$_.ProcessId -Force }"

bench:
> $(BASH) scripts/06-bench.sh

health:
> $(BASH) scripts/07-healthcheck.sh

dsh:
> $(BASH) scripts/04-install-dsh.sh

# ---------------- 微调（WSL2 内，64GB 上未验证） ----------------
finetune:
> $(BASH) scripts/10-finetune.sh

export:
> $(BASH) scripts/11-export-gguf.sh

clean:
> rm -rf scratch logs/*.log.__rot__
> find . -name '*.ps1.bak' -delete
> @echo 已清理临时文件；权重/引擎/日志未删除，要清权重请手动删 models/

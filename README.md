# /acc — trocar de conta no app Claude (Windows)

O comando `/acc` troca o app Claude desktop entre contas salvas **sem fazer logout**. Ele serve, por exemplo, para usar uma conta pessoal e uma conta do trabalho no mesmo PC, digitando só `/acc 1` ou `/acc 2` dentro do app. Também dá para escolher quais grupos da barra lateral (e as sessões deles) aparecem nas duas contas.

> Projeto não oficial, sem vínculo com a Anthropic. Funciona só no **Windows**, com o app Claude desktop. Foi testado com a versão da Microsoft Store.

## Instalação

Num terminal com o Claude Code:

```
/plugin install acc --marketplace ian42t/claude-acc
```

Responda `y` para adicionar o marketplace e escolha o escopo (usuário). Ou, num terminal comum:

```
claude plugin install acc --marketplace ian42t/claude-acc
```

Depois, abra uma sessão nova no app e digite `/acc ajuda`.

## Primeira vez

1. Com a primeira conta logada no app: `/acc salvar pessoal`
2. `/acc sair`: vai para a tela de login **sem** fazer logout.
3. Entre com a outra conta. Quando o navegador abrir, escolha **"Usar outra conta"**, senão o Google reaproveita a conta que já está logada.
4. `/acc salvar trabalho`

A partir daí, use `/acc 1` e `/acc 2` (ou `/acc pessoal` / `/acc trabalho`). Só `/acc` lista as contas.

## Compartilhar grupos entre as contas (opcional)

Cada conta tem a própria barra lateral e as próprias sessões. Para levar grupos de uma conta para a outra:

```
/acc principal pessoal        # esse perfil recebe tudo o que é feito nas outras contas
/acc compartilhar meu-grupo   # as outras contas recebem esse grupo e as sessões dele
/acc grupos                   # mostra o que está configurado
/acc parar meu-grupo          # para de compartilhar
/acc aplicar                  # aplica agora na conta atual, sem trocar de conta
```

A cópia acontece a cada troca de conta (ou com `/acc aplicar`). Se a mesma sessão existe nas duas, vale a versão mais recente. Uma sessão apagada numa conta não volta pela cópia.

## Regras importantes

- **Nunca use "Log out" no app numa conta salva.** O logout cancela a sessão no servidor, e o perfil salvo para de funcionar. Para entrar com outra conta, use `/acc sair`.
- Trocar de conta **fecha e reabre o app**, e isso encerra as sessões do Code que estiverem rodando.
- Os chats da aba Chat (claude.ai) ficam nos servidores, separados por conta. Esses não dá para compartilhar.
- Antes de cada troca é feito um backup em `%USERPROFILE%\.claude-desktop-swap\backups`. O log da última troca fica em `%USERPROFILE%\.claude-desktop-swap\last-run.log`.

## Como funciona

`bin/cdswap.ps1` guarda, por perfil, só o cookie de sessão do app (`Network\Cookies`) e três entradas de login do `config.json`, na pasta de dados do app. Esses dados ficam em `%USERPROFILE%\.claude-desktop-swap\profiles` e continuam criptografados pelo Windows para o seu usuário (DPAPI): só funcionam na sua conta do Windows, neste PC. Nada é enviado para lugar nenhum.

Na troca, o script fecha o app, salva o perfil atual, coloca o login do outro perfil e reabre o app. Ele roda num processo separado, criado pelo WMI, porque um processo filho do app morreria junto com ele.

O script também funciona sozinho no PowerShell (`powershell -ExecutionPolicy Bypass -File bin\cdswap.ps1 help`). Ele pode trocar junto a conta do Claude Code no terminal, se você usa o `cswap` (`cdswap link <perfil> <conta do cswap>`).

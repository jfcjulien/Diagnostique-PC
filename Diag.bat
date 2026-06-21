@echo off
REM ============================================================================
REM  LANCEUR DE L'OUTIL DE DIAGNOSTIC SUPPORT N1
REM ----------------------------------------------------------------------------
REM  COMMENT UTILISER :
REM   1. Placez Diag.bat et Diag.ps1 dans le MEME dossier.
REM   2. Double-cliquez sur Diag.bat (PAS sur le .ps1).
REM   3. Une fenetre UAC s'affiche : cliquez sur "Oui" (droits admin requis pour
REM      les tests S.M.A.R.T., registre HKLM, dossiers systeme...).
REM   4. La fenetre console reste masquee, seule l'interface graphique apparait.
REM
REM  EXPLICATION DES PARAMETRES PowerShell :
REM   -ExecutionPolicy Bypass  : autorise l'execution du script sans signature
REM   -STA                     : mode mono-thread requis par WinForms
REM   -WindowStyle Hidden      : masque la fenetre console PowerShell
REM   -File                    : execute le script .ps1 indique
REM
REM  Le script gere lui-meme l'auto-elevation UAC : meme s'il est lance sans
REM  droits admin, il se relancera automatiquement en demandant l'elevation.
REM ============================================================================

REM  %~dp0 = dossier ou se trouve ce .bat (le .ps1 doit etre a cote)
powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0Diag.ps1"

{
  "$schema": "https://opencode.ai/desktop-theme.json",
  "name": "Vibranium",
  "id": "vibranium",
  "light": {
    "palette": {
{{ #light }}
      "neutral": "{{ background }}",
      "ink": "{{ foreground }}",
{{ #else }}
      "neutral": "{{ foreground }}",
      "ink": "{{ background }}",
{{ #end }}
      "primary": "{{ accent }}",
      "success": "{{ green }}",
      "warning": "{{ yellow }}",
      "error": "{{ red }}",
      "info": "{{ blue }}",
      "accent": "{{ purple }}",
      "interactive": "{{ accent }}",
      "diffAdd": "{{ green }}",
      "diffDelete": "{{ red }}"
    }
  },
  "dark": {
    "palette": {
{{ #light }}
      "neutral": "{{ foreground }}",
      "ink": "{{ background }}",
{{ #else }}
      "neutral": "{{ background }}",
      "ink": "{{ foreground }}",
{{ #end }}
      "primary": "{{ accent }}",
      "success": "{{ green }}",
      "warning": "{{ yellow }}",
      "error": "{{ red }}",
      "info": "{{ blue }}",
      "accent": "{{ purple }}",
      "interactive": "{{ accent }}",
      "diffAdd": "{{ green }}",
      "diffDelete": "{{ red }}"
    }
  }
}

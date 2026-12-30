"""Build declaration value object shared by manifest validation and generators."""
from __future__ import annotations

from dataclasses import dataclass, field


@dataclass
class BuildSpec:
    builder: str = "make"
    component: str = ""
    env_var: str = ""
    entry_env_var: str = ""
    produces: list[str] = field(default_factory=list)
    make_targets: list[str] = field(default_factory=list)
    make_vars: dict[str, str] = field(default_factory=dict)
    cmake_targets: list[str] = field(default_factory=list)
    output_env: dict[str, str] = field(default_factory=dict)
    description: str = ""

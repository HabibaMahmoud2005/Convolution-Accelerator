# Team Contributions

This document summarizes the contributions and responsibilities of each team member throughout the design, implementation, simulation, and optimization of the `conv_accel` project.

## 1. Team Members and Responsibilities

| Name | GitHub | Main Responsibilities |
| :--- | :--- | :--- |
| Habiba Mahmoud | [@HabibaMahmoud2005](https://github.com/HabibaMahmoud2005) | Overall design, output system, optimization, and tuning |
| Ali Tharwat | [@Ali-Tharwat8](https://github.com/Ali-Tharwat8) | Overall design, simulation, input system, and tuning |
| Mariam Ramadan | [@mariamramadan0306](https://github.com/mariamramadan0306) | Overall design, input system, and tuning |
| Youssef Afify | [@Youssef-Afify](https://github.com/Youssef-Afify) | Overall design, simulation, output system, and tuning |

## 2. Contribution Breakdown

| Project Area | Contributors | Responsibilities |
| :--- | :--- | :--- |
| Architecture & RTL Design & Testbenches | All members | System architecture, module design, and hardware implementation |
| Simulation | Ali, Youssef | Simulation environment, testbench development, and functional verification |
| Input System | Ali, Mariam | Input loading, image SRAM interface, and row-feeding logic |
| Output System | Habiba, Youssef | Output processing, SRAM storage, and output streaming |
| Optimization & PPA Tuning | All members | Timing, area, and power optimization, followed by physical-design tuning |

## 3. Collaborative Work

In addition to their primary responsibilities, all team members contributed to:
- Reviewing and discussing architectural decisions.
- Debugging integration issues and resolving design problems.
- Evaluating optimization opportunities and their impact on PPA.
- Running full-design simulations and validating functionality.
- Reviewing implementation results and tracking optimization progress.

## 4. Verification and Final Integration

The team collaboratively worked on integrating the individual modules into the complete accelerator and validating the final design through:
- Unit-level and full-system simulation.
- Functional verification across the supported test cases.
- Synthesis and physical-design flow using LibreLane.
- Timing, area, and power analysis.
- Design-rule and layout verification.
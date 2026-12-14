addpath(genpath('seistr'));
addpath(genpath('subroutines'));
addpath(genpath('SegyMAT'));
addpath('D:\L\toolbox\mtimesx\src');
addpath(genpath('inexact_alm_rpca'));

%% Load Data
% Read data 
view1_data = ReadSegy('monitdata1.segy'); 
view2_data = ReadSegy('monitdata2.segy');
view3_data = ReadSegy('monitdata3.segy');

% Unify data dimensions (crop to the minimum size)
min_time = min([size(view1_data,1), size(view2_data,1), size(view3_data,1)]);
min_traces = min([size(view1_data,2), size(view2_data,2), size(view3_data,2)]);
view1_data = view1_data(1:min_time, 1:min_traces);
view2_data = view2_data(1:min_time, 1:min_traces);
view3_data = view3_data(1:min_time, 1:min_traces);

% the V dimension can be automatically expanded by adding more view_data
noiseData = cat(3, view1_data, view2_data, view3_data);

%% HDP Denoising (with structure-oriented soft constraint)
% Basic parameter settings
opts = set_parameter('initK',40, 'initT',30, 'initDim',100, 'tol',1e-4, 'display',1, 'init',2);

% --- Core parameter configuration  ---
opts.itermax = 100;      % Recommended global maximum iterations to prevent accidental infinite loops
opts.T_burn = 50;        % Number of unconstrained warm-up iterations in the first stage (replaces your original maxIter1)
opts.fix_iter = 10;      % Number of fixed update iterations after calculating the target once in the SOMF stage (replaces your original maxIter2)

% --- Structural soft constraint parameters ---
opts.lambdaC = 1.0;      % Structural constraint weight
opts.alphaSOMF = 1.0;    % Target matrix mixing parameter

% --- Optional parameter section: If left commented out, the function will automatically use default values internally ---
% opts.somfHalfWidth = 8;     % Default value is 8
% opts.somfMedianWindow = 2;  % Default value is 2
% opts.Th = 0.74;             % If enabled, SOMF trigger is determined by the "dynamic change rate of the dip field"; if not, it defaults to triggering at iteration T_burn

% Execute two-stage soft constraint processing
[mogParam, lowRankRes, recover] = hblr(noiseData, opts);

%% Calculate residuals and write each data slice separately
for v = 1:size(noiseData, 3)
    residual = noiseData(:,:,v) - recover(:,:,v);
    
    % Maintain xinhao(signal)/noise prefixes and dynamic indices as before
    sigName = sprintf('singal_monitdata%d-7-100-20.segy', v);
    noiName = sprintf('noisemonitdata%d-7-100-20.segy', v);
    
    WriteSegy(sigName, residual, 'dt', 0.0004);
    WriteSegy(noiName, recover(:,:,v), 'dt', 0.0004);
end